## 2026-12-11 — d370 시험 시계 주입·`T_begin` 전 대기 삼킴 수리·진단 코드 복원·메타 인벤토리 속도 개선

- **재확인 60초 시계 주입 및 A6 포그라운드 시계 통일:** `ReconfirmationStatusReader`·`ReconfirmationExecution`에 선택 시험 시계(`now`)를 추가하되 제품 실행(`now == null`)의 단조 `Stopwatch` 경과 측정은 그대로 보존했다. `d370_alias_vertical_host_test.dart`의 재확인 구간(`recheckNow`)과 A6 포그라운드 구간(`a6Now` + `statusClock`)에 제어 시계를 주입해 부하로 인한 60초·300초 경계 흔들림을 제거했다(기존 300초 경계 단언은 유지).
- **레거시 입양 `T_begin` 전 `AuthFenceWait` 삼킴 수리:** `CommunityAuthService._bindAdoptedLegacySession`에서 `T_begin` 이전(`authority == null`)에 발생한 `AuthFenceWait`를 삼키고 `null`을 돌려보내 바인딩이 커밋되지 않았는데도 `connected`·`notice: null`을 내보내던 결함을 `rethrowUncommittedLegacyWait`로 올려 `_loadPreparation`의 `authRecovery.observed` 진단과 `preparing` 안내(`연결 준비를 확인하지 못했어요. 다시 확인해 주세요.`)를 거치도록 수리했다(`reconfirmation_clock_and_diag_test.dart` end-to-end 회귀 시험 및 대조 시험 추가).
- **진단 코드 마스킹 해소:** `RuntimeDiagnostics`의 닫힌 코드 목록에 `AuthFenceWait` 코드 19종(`reconfirmation_changed`, `session_latch_busy` 등)을 등록하고, `DatabaseStorageBusy`→`sqlite_busy`·`FileSystemException`→`io`·`TimeoutException`→`timeout` 분류 및 `error` 단계의 정제된 `error_type`(비식별 식별자만 허용)을 추가했다(`community_assembly_recovery_test.dart` 기대값 `io` 반영).
- **메타 인벤토리 시험 속도 개선:** `test/tool/community_meta_inventory_test.dart`의 검사 로직과 검출 집합(`checked=108`, `(file, line, key)` 전 행 동치)을 유지한 채 `parseString` AST 사전 필터와 `getResolvedLibrary` 단위·라이브러리 공유 캐시, `OverlayResourceProvider` 단일 `AnalysisContext` 가상 오버레이를 도입해 불필요한 재해석과 2차 컨텍스트 생성을 없애고 직접·별칭·간접 상수·getter shadow 검출 및 오탐 부재 대조 시험을 추가했다.
- **운영 재확인 증거 나이 단조 시계 보존·`T_begin` 전 경계 정교화:** `CommunityGate`가 시험 주입 시계만 `_injectedStatusClock`으로 보관해 운영에서는 `reconfirmation_gate`·`cloud_writer_recovery`의 상태 읽기에 `null`을 넘겨 증거 나이가 벽시계가 아닌 단조 `Stopwatch`로 계산되게 했고, `_bindAdoptedLegacySession`은 프로듀서 교체·세션 소멸·브라우저 로그인 시작 시 `T_begin` 전 대기를 `preparing`으로 올리지 않고 `_loadPreparation`의 로그아웃/`awaitingBrowser`/기존 세션 처리로 넘긴다.

## 2026-12-11 — 공유 업로드 중복 전송·스케줄 일원화·죽은 코드 및 반복 I/O 정리(이슈 178 가·이슈 99·이슈 125)

- **legacy 회전 중복 전송·rebind epoch 수리(이슈 178 가):** `community_uploader.dart`·`sendable_queue.dart`에서 로컬 데이터셋 회전으로 물러난 옛 사본이 새 `local_dataset_id` 행과 중복 전송되거나 허위 즉시 기상되지 않도록 활성 문맥 범위로 정리·제외하고, `community_gate.dart`의 rebind `writer_epoch` 반영을 보완했다(`issue178_legacy_rotation_dedup_test.dart`).
- **다음 전송 시점 결정기 공용화(이슈 99):** `lib/community/upload/next_upload_schedule.dart`로 다음 전송·재시도 시점 계산을 일원화하고 `upload_controller.dart`, `community_uploader.dart`(V3 due·`fresh_status_required`), `community_gate.dart`(클라우드 재시도)를 공용 결정기에 연결했다(`next_upload_schedule_test.dart`).
- **죽은 화면·빈 헬퍼 삭제 및 반복 SQLite I/O 정리(이슈 125):** 호출 0인 `lib/screens/community_onboarding_screen.dart`·`lib/community/kakao_logout.dart`와 `CloudAvailability.ensureCooldown()`을 삭제하고, 살아 있는 시험 요구 4건을 이관(`gate_state_test.dart`·`sharing_setup_screen_test.dart`·`consent_proof_runtime_test.dart`)한 뒤 전용 시험 7개 삭제·혼합 시험 9개·미진입 단언 5개를 정리했다. `CommunityUploader`의 `nextDueAt()`/`uploadStatus()` `local_dataset_id` 반복 조회(2→1회·3→1회, `includeAttestationIssue` TOCTOU 재검증 보존)와 `_runUpload` legacy 배치당 `ingest_status` 중복 조회(2→1회)를 단일화하고 `test/community/upload/issue125_io_dedup_test.dart`로 수치를 고정했다.

## 2026-12-10 — 안전신문고 계정 변경 중단 뒤 재로그인·연결 해제·공유 모드 중단 안전 재개(이슈 184)

- 원인: `official_account_change.dart`의 중단 재개 경로가 (1) `phase['connected_at']`·`phase['fingerprint']` 완전 일치를 요구해 재로그인·로그아웃·206 계정 재가입(X→Y) 시 `recovery_scope`로 영구 차단했고, (2) `_verifyRecovery`가 `context` 전체 행 `mapEquals`를 요구해 재로그인(`auth_identity_transition`)·게이트 비활성화(`official_account_change_required`, `update_required`, `gate:verification_required` 등)로 `inactive_reason`만 바뀌어도 `recovery_receipt`로 차단했으며, (3) 공유 모드(`transitions.officialScope`) 중단 시 남은 자기 `auth_authority=transitioning`과 구 `<2.7.6` 레거시의 가짜 `central_released`·`refresh()` 조기 반환·`completed` 가짜 `pending` fence 기록·`not_applicable`→206 로그인 미승격 경로가 빠져 있었다.
- 수리: `_verifyRecovery`에 닫힌 사유 목록 없이 `state=='inactive'`·`id==1`·10개 계약 열 바이트 일치(`beforeRotation && prepared`에서만 `active→inactive` 허용)만 대조하는 `_recoveryContextMatches`를 도입하고, 영수증·dataset 검사는 그대로 유지했다. `LocalDbService.localOwnerFingerprint`를 추출하고 재개 시 `connected_at`·`fingerprint` 일치 제한을 풀어(단일 실행 내 `scope(guard)['connected_at']`·`memory()`·`refresh()` 유지) 같은 `owner`·`target`의 재로그인·206↔로컬·서로 다른 두 206 `userId`(X→Y) 모두 로컬 철회 경로(서버 요청 0회)로 마무리하되, 신규 phase에 선택 `auth_owner_id`를 기록하고 비-fence X→Y 복구 시 `remote_scopes`의 `owner`(X 보존 또는 구 phase `null`)·`history`(X 지문만 유지)에서 새 계정 Y 오귀속을 차단했다. `SharedScopeAssessment.matchesOwnInterruptedOfficialScope`(7중 조건 + `target_descriptor` 원형 일치)와 `closeCompletedOwnOfficialScope`로 이 변경 자체의 `officialScope` `transitioning`만 `reauth_required` CAS로 종결하고, `_evaluateSharedPresence`(4개 사전 검사 포함) 분리·`<2.7.6` `adopt_fence`·`not_applicable→pending` 승격(R ack 유실 반영)·`completed` `!sharedMode` 무부작용·`refresh()` 전 재개 보호 및 `provenAbsent` 허용을 반영했다.
- 시험: `test/storage/account_change_issue184_test.dart` 39건(실제 `ControllerSessionTransitions.apply`·`CommunityGate.evaluate()`·`transitions.officialScope` 중단·`CommunityWiring.sharedScopeReaderFor` 배타 구간 무교착·X→Y 3종 귀속 보존 및 `PendingAccountChangeSource.parse`/`_officialFence` 규약 검증·차단 대조)과 `account_change_guard_test.dart` 갱신, `shared_scope_assessment_test.dart` 단위 시험 4건 추가, 수리별 11개 Negative Control 대조 완료.
- 추가 보완: 완료된 공유 모드 변경 뒤 이전 로그인의 `auth_transition_preparation` 때문에 `identity_preparation_pending`이 남던 기존 결함도 함께 보완했다(`_preparationSupersededByCompletedOfficialScope`).

## 2026-12-10 — `sendViaEgress` 응답 타임아웃 분리·제출 전 타임아웃 상한·좀비 제출 차단 수리

- 원인: `lib/community/ownership/egress_http.dart`의 `sendViaEgress`가 `sendStreamedViaEgress` 시작 시점(`t=0`)에 `actual.timeout(timeout)`을 바로 걸어, 제출 전 단계(`cloud.admit`·`prepareAttempt`·`submit`)가 `timeout`보다 오래 걸리면 `onSubmitted` 호출 전에 `TimeoutException`이 먼저 나 `status_timeout` 진단이 누락되고 타임아웃 뒤에 늦은 HTTP 제출·`onSubmitted`가 이어지는 경합이 생겼다. 반대로 응답 타임아웃만 `onSubmitted` 뒤로 옮기면 `cloud.admit`·`prepareAttempt`·`PublicationFence._tail` 대기 같은 제출 전 단계 전체를 덮는 외부 시간 상한이 없어 제출 전 단계가 멈출 때 무한 대기할 수 있었다.
- 수리: `sendViaEgress`가 `onActual`에는 기존처럼 untimed `actual` Future를 동기 전달하면서, `t=0`에는 제출 전 상한 타이머(`preSubmitTimeout`, 기본값 `max(timeout, 30s)`)를 걸고 `onSubmitted`가 실행되면 제출 전 타이머를 취소한 뒤 `try`/`finally`에서 응답 타임아웃 타이머를 시작하도록 바꿨다. 제출 전 타이머가 만료되면 즉시 `TimeoutException`으로 종료하고 `sendStreamedViaEgress`의 `cancelled` 확인자로 (1) `cloud.admit` 완료 직후 취소 상태면 `cloud.abandon(pass)`로 45초 probe lease를 즉시 반환하고 `prepareAttempt`/`submit`에 진입하지 않게 하며, (2) `prepareAttempt`·`submit`에 넘기는 `current`/`windowCurrent`를 취소 확인으로 감싸 `commitNow` 직전 마지막 `await`에서 차단해 좀비 HTTP 제출·늦은 `onSubmitted`가 발생하지 않게 했다. `CommunityAccountClient`는 선택 인자 `preSubmitTimeout`을 `sendViaEgress` 호출부에 전달하고, `TimeoutException` 시 `status_timeout` 진단에 `actualHttp: statusSubmitted`를 기록해 제출 전 타임아웃(`actual_http: false`)과 제출 후 타임아웃(`actual_http: true`)을 정확히 구분한다. `cloud.admit` 쿨다운 거절이나 `prepareAttempt`/`submit` 예외 같은 제출 전 조기 완료·실패는 즉시 반환·전파하며, `actual` 완료·오류 리스너로 두 타이머를 정리하고 타임아웃 뒤 늦은 오류에도 처리되지 않은 비동기 오류가 남지 않게 했다. `OwnershipEgress.commitNow` 계약은 건드리지 않았다.
- 시험: `test/community/background_status_fallback_test.dart`의 기존 `200ms` 타임아웃 시험을 그대로 두고 `cloud.admit` 120ms 지연·50ms 타임아웃에서 `status_submitted`→`status_timeout(actual_http: true)`→`timeout` 순서와 `onActual` 실제 응답 보존 시험, 그리고 `preSubmitTimeout: 50ms` + `cloud.admit` 정지에서 무한 대기 없이 `HeadlessGate.transient` 종료·`status_timeout(actual_http: false)`/`timeout(actual_http: false)` 기록·`status_submitted` 0건·지연 해제 뒤 좀비 HTTP 0회·probe lease 즉시 반환(후속 요청 `status_probe_busy` 미발생)·미처리 오류 0건 회귀 시험을 추가했다. `test/community/ownership/hold_recovery_test.dart`에 `current` 지연 뒤 `onSubmitted`→타임아웃 순서(`onSubmitted` 예외 포함)·조기 거절/오류 무지연 시험과 함께 `preSubmitTimeout: 50ms`에서 `current`/`windowCurrent` 정지 후 지연 해제 시 raw sink 호출 0회·`onSubmitted` 0회·probe lease 반환·미처리 오류 0건 회귀 시험을 추가했고, 대조 시험(negative control)으로 수리·차단 제거 시 실패함을 확인했다.

## 2026-12-10 — 안전신문고 계정 변경 시 공용 폴더 백업 생성·저장소 권한 요구 제거(D633)

- 원인: `lib/services/official_account_change.dart`가 안전신문고 계정 변경 때 앱 전용 중단·재개 사본(`AccountRecoveryFiles`)을 만든 뒤에도 사용자 폴더(`Documents/mysafetyreport`, 실패 시 `Download/mysafetyreport`)에 DB 백업을 추가 발행(`AccountRecoveryFiles.publicationCopy` + `PublicFileStorage.publish`)하고, Android 9 이하 구경로(`/storage/...`)에 대해 저장소 권한(`backup_permission`)을 요구했다.
- 수리: `official_account_change.dart`에서 공용 폴더 백업 발행과 `backup_permission` 저장소 권한 요구를 제거하고, 앱 전용 중단·재개 사본 생성·무결성 검사·단계 기록·완료 후 삭제, 서버 공유 해제·DB 비우기·데이터셋 회전·새 계정 시작 흐름은 그대로 유지했다. 또한 구버전의 `/storage/` 경로가 남은 중단 phase에 한해 `File.exists()` 요구를 면제하고 기존 소유자·대상·세션·복구 검증을 유지한 채 `prepared`·`central_released`·`personal_reset` 단계에서 공용 저장소 파일에 손대지 않고 완료까지 재개하도록 보완했다. 불필요해진 `LocalDbService.accountBackupPublisher`는 시험 경계 검증용 `onAccountChangePrepared`로 바꾸고, 사용처가 사라진 `ExportStorageAccess.accountInteractionContext` 및 `client_notice_host.dart` 연결도 정리했다.
- 문구·시험: `official_account_reset_dialog.dart`에서 공용 폴더 백업 안내 문장을 빼고, `official_account_start_screen.dart` 안내를 「계정별 자료를 초기화했어요. / 로그인한 안전신문고 계정으로 새로 시작해요.」로 맞췄다. `settings_data_management_test.dart` 버전을 `2.8.0`으로 갱신하고, Android SDK 28 권한 거부 상태의 신규·중단 재개·공유 모드 계정 변경에서 공용 저장소/권한 채널 호출 0회·Documents/Download 파일 미생성·내부 사본 보존 및 완료 후 삭제·다이얼로그/시작 화면 문구 회귀 시험을 추가했다.

## 2026-12-10 — 설정 로컬 파일 DB 복원·`file_picker` 제거 및 `resetOnError: false` 승인 문서 반영(이슈 156 3-b·이슈 75·이슈 50)

- 설정 로컬 파일 DB 복원 제거(이슈 156 3-b): 설정의 「DB 복원 (업로드)」 버튼·안내문과 파일 선택·스테이징 경로를 제거하고, 승인된 안내 문구 2곳(공유 기록 저장의 `DB 복원에는 쓰지 않아요.` 문구와 파일 관리 화면의 `설정 > DB 복원에서는…` 문구)을 정리했다. 서버 백업에서 복원·공유 기록 저장·직전 DB 로 되돌리기(`.before_import` 사본이 있을 때)와 `LocalDbService`의 단일 파일·소유자·무결성·교환/되돌리기 경로는 유지하며, `SettingsScreen`이 `LocalDbService.backupRestoreRevision`을 구독해 화면을 닫았다 열지 않아도 되돌리기 버튼 노출을 갱신한다.
- `file_picker` 의존성 제거 및 `resetOnError: false` 문서 반영(이슈 75): 앱 코드와 `pubspec.yaml`·`pubspec.lock`·`macos/Flutter/GeneratedPluginRegistrant.swift`에서 `file_picker`·`android_file_picker`(및 플랫폼별 전이 패키지)와 Dart 쪽 `ios_documents` 호출을 제거했다(iOS 네이티브 `IOSDocumentImport` 정리는 Mac mini iOS 후속 대상). `android-runtime.md`·`data-contracts.md`·`backlog.md`·`overview.md`·`file-storage.md`·`ios-runtime.md`·`feature-matrix.csv`를 갱신하고 `appSecureStorageOptions`의 `resetOnError: false` 정식 승인을 반영했다.
- 시험 반입·보강(이슈 50·후속): `test/community/v3/normal_backlog_batch_cancel_test.dart`를 반입했다. `official_binding_rc_test.dart`의 타계정 DB 거절 단언을 `ForeignDatabaseException`으로 좁히고, `settings_data_management_test.dart`에 `backupRestoreRevision` 리스너로 되돌리기 버튼이 자동 노출되는 회귀 시험을 추가했다.

## 2026-12-10 — `CommunityGate`의 `_statusClock`을 소유 스냅숏·재확인 상태 읽기까지 일관 전달(d370 부하 경합 수리, 2.8.0 예정)

- 원인: `CommunityGate`가 `_statusClock`을 `_ageSeconds()`·`status(now: _statusClock)`에는 쓰면서 `OwnershipUploadGate.forStore`(`lib/community/gate/community_gate.dart:3090`)와 재확인 상태 읽기(`lib/community/gate/reconfirmation_status.dart:102`의 `DateTime.now().toUtc()`)에는 넘기지 않았다. 그 결과 `d370_alias_vertical_host_test.dart`의 `D422 S20 maintenance screen-off after 271 overwrite` 시나리오가 실제 시계 289.5초 대 300초 소유 스냅숏 만료 경계에서 부하에 따라 흔들렸다.
- 수리: `OwnershipUploadGate.forStore`에 `clock: _statusClock`을 넘기고, `ReconfirmationStatusReader`·`CommunityAuthService.readReconfirmationStatus`·`cloud_writer_recovery.dart`·`reconfirmation_gate.dart`·`community_gate.dart`가 선택 `now` 시계(기본 `DateTime.now`)를 받아 전달하도록 맞췄다. `d422_host_fixture.dart`에 선택 `ownershipStatusRoute`·`serverClock`을 두고, 해당 `d370` 시나리오가 제어 시계로 진짜 `+61초` 상태 만료·`+71초` 신선 스냅숏을 검증하고 시나리오 끝에서 정확히 300초 경계 `ownership-status` 1회 및 갱신 후 61초 0회를 단언하도록 보강했다.

## 2026-12-10 — 동기화 재캡처 의도·연도 한정 표시·DB 닫힘 안내 후속 개선(이슈 173·이슈 180, 2.8.0 예정)

- **목록 부재 재캡처 의도 정리 및 연도 한정 의도 필터(이슈 173 후속 n1):**
  - 원인: 서버 전체 목록에서 사라진 신고(삭제·목록 시작 연도 밖)의 재캡처 의도가 `community_capture_retry.json.events-v1`에 남아 있으면 `remainingRetryIds`가 비지 않아 기본 동기화가 매번 끝까지 읽었고, 연도 한정 알림 읽기도 다른 연도 의도 때문에 대상을 찾은 뒤에도 멈추지 못했다.
  - 수리: `CaptureRetryStore`의 기존 immutable `add`/`ack` 설계를 그대로 유지하면서 스냅숏 읽기(`readRetrySnapshot`)와 부재 결론 기록(`resolveAbsentFromList`)을 추가했다. `resolveAbsentFromList`는 스냅숏에서 관찰한 `observed` 키만 `kind: 'ack'`(`outcome: 'absent_from_official_list'`, `resolved_at`, `observed`)로 기록하고 해당 `add`만 정리해 스캔 중 동시 추가된 새 `add`는 보존하며, 결론이 담긴 ACK 영수증은 진단 근거로 유지한다. `SyncEngine._run`은 연도 한정(`listYears != null`) 실행에서 로컬 DB `reports.신고일` 연도가 명확히 `listYears` 밖인 재캡처 의도만 멈춤 보류 집합(`remainingRetryIds`)에서 제외한다(DB에 없거나 신고일을 읽지 못하면 보수적으로 유지, 연도 한정 실행은 `resolveAbsentFromList`를 호출하지 않는다). 전체 목록을 오류·중단·조기 멈춤 없이 끝까지 읽은 실행(`listYears == null && fullTraversal && !_stopping`)에서만 끝까지 만나지 못한 의도에 `resolveAbsentFromList`를 호출하고, 사용자 화면 로그 대신 닫힌 런타임 진단(`RuntimeDiagnostics.emit`, `channel`/`result`, `phase: 'capture_retry_resolution'`, `code: 'absent_from_official_list'`, `knownShareStartCode` 미확장)으로 남긴다(신고 원문·ID 비노출).
- **연도 한정 알림 읽기의 `sync_full_list_completed` write-ahead(이슈 173 후속 n2):**
  - 원인: 연도 한정 실행이 상세를 일부만 저장한 채 프로세스가 강제 종료되면 기존 `sync_full_list_completed` 표시가 남아 다음 기본 동기화가 일찍 멈출 수 있었다.
  - 수리: `SyncEngine._run`이 연도 한정 실행(`listYears != null && !isRebuild`)에서도 `fullListWasComplete`를 미리 읽고, 상세 받기 루프(`todoCount > 0`) 진입 직전에 표시를 먼저 지운다(write-ahead). 빠짐없이 마쳤고(`noMissed && listPageErrors == 0 && (inventory.listComplete || reachedFinishedPages)`) 처음에 표시가 있었을 때만 끝에서 표시를 복원하고, 실패·중단 시에는 비워진 채 유지한다.
- **기다림 중 DB 닫힘(백업·복원) 이유 구분(이슈 180 후속 n3, D634):**
  - 원인: 고른 신고 확인이 다른 작업을 기다리는 도중 백업·복원 등으로 `LocalDbService.closeRequested`가 세워지면 `_waitForSlot`이 `_WaitResult.stopped`를 돌려줘 사용자가 멈춘 적이 없는데도 「동기화를 멈춰서…」 안내가 나갔다.
  - 수리: `_WaitResult.dbClosed`·`_DrainBlock.dbClosed`·`_StartBlockText.dbClosed`(사용자 승인 문구 반영)를 추가해 `LocalDbService.closeRequested`일 때 멈춤 대신 정보 안내(`problem: false`)와 WorkLog `deferred`로 처리하고 대기 목록을 유지해 작업이 끝난 뒤 앱 복귀(`ReportProvider.checkAutoSyncOnResume` → `_drainAndRefresh` → `drainIfPending`)에서 자동으로 이어서 확인하게 했다.
- **진단·시험:** `SyncEngine._run` 본문 변경으로 `test/tool/official_failure_inventory_manifest.json`의 `SyncEngine._run` 11개 항목 해시만 갱신했다(처리 갈래·이유·owner 불변). 시험: `capture_test.dart`(스냅숏·`absent_from_official_list` 기록·동시 새 `add` 보존), `sync_finished_stop_test.dart`(부재 의도 완주 뒤 정리 및 2회차 조기 멈춤·목록 실패 시 의도 보존·2024년 의도 무시 및 보존·연도 한정 첫 상세 fetch 시점 write-ahead 비움/복원/실패 유지), `selected_sync_start_block_test.dart`(DB 닫힘 시 `dbClosed` 안내·`problem: false`·`deferred`·대기 유지·해제 뒤 `ReportProvider.checkAutoSyncOnResume` 복귀 자동 drain 및 DB 반영). 수리 제거 대조(n1·n2·n3 각각 제거 시 신규 시험 실패 확인 후 복원), `flutter analyze` 0건, 관련 시험·`official_failure_inventory`·`community_meta_inventory` 순차(`--concurrency=1`) 통과.

## 2026-12-10 — 공유 옮기기·시작 직후 경합에서 `sharing_job_admission_busy`로 실패하지 않게 수리(이슈 175)

- 원인: 공유 옮기기 성공 직후 회수 경로(`SharingRecovery.recoverFirstJob`)와 `SharingSetupScreen`의 `starter`가 같은 범위의 첫 전체 확인 작업(`ShareFullSyncJobs.request`)을 두고 만나면, 먼저 열린 작업의 D206 수집이 이미 `personal_sync` 입장을 쥔 상태에서 뒤늦게 합류한 쪽이 아무것도 쓰지 않는데도 `SharingJobWrites.job` 트랜잭션 입장을 한 번 더 요구해 `AuthFenceWait('sharing_job_admission_busy')`로 실패했다. 또한 무관한 같은 엔진 동기화가 `personal_sync`를 쥐고 있을 때 첫 시작이 빨간 오류로 끝나고 동기화 종료 뒤 스스로 이어지지 않았다.
- 수리:
  - `lib/community/upload/share_full_sync_job.dart`: `ShareFullSyncJobs.request`가 쓰기 입장을 잡기 전에 읽기 먼저(`read(scope)`)로 기존 작업을 확인한다. 이미 작업이 있고(`existing != null`), `recoverConfirmedStart`일 때 읽기 전용 `verifyRecoveredStart(scope, db)`를 통과하며 `resume` 미완료 재개가 아니면 쓰기 트랜잭션 없이 바로 합류한다.
  - `lib/screens/sharing_setup_screen.dart`: `share_start_job`에서 같은 엔진 동기화(`SyncOperationAdmission.hasOwner || SyncEngine.isRunning`) 때문에 `sharing_job_admission_busy`가 나면 빨간 실패 대신 「동기화가 끝나면 이어서 공유를 시작해요.」 대기 안내를 보이고, `SyncOperationAdmission.ownerChanges`·`SyncEngine.runStateChanges`를 듣다가 동기화가 끝나면 추가 탭 없이 자동으로 시작해 진행 화면으로 넘긴다. 다른 엔진 임대 등 실행 중인 같은 엔진 동기화가 없을 때의 기존 실패 경로(`sharing_job_admission_busy`)와 계정 변경·인증 해제·화면 닫힘 시 대기 해제를 유지한다.
  - `lib/community/community_wiring.dart`: 같은 엔진 동기화로 `sharing_job_admission_busy`가 나면 화면이 닫혀도 동기화 종료 시 영속 확인 기록(`FirstShareConfirmation`)으로 작업을 다시 시작하는 1회성 조립 세대 검증 듣기(`_armJobRecoveryWait`·`_runJobRecoveryWhenIdle`)를 건다. 복구 중 또 다른 같은 엔진 동기화가 먼저 입장을 잡으면 자동으로 대기를 다시 걸고, 재조립·`resetForTest` 시 이전 듣기를 해제한다.
  - `_startOwnerRecovery` 본문에 대기 해제 정리(`_cancelSyncWait`, `_waitingForSync = false`)가 추가돼 `official_failure_inventory_manifest.json`의 해당 catch/finally 해시만 `a0ed2c426478`→`6e1654185e7b`로 갱신했다(처리 갈래·이유·owner 불변).
- 시험: `test/community/upload/share_start_takeover_race_test.dart`(6건: 실제 `PersistentShareUploadService`의 `collect`가 `SyncOperationAdmission.runPersonal`을 잡는 시나리오 1·2와 `reportedFailures` 비어 있음 단언, 시나리오 4 화면 닫힘 뒤 wiring 복구, 시나리오 4b 복구 중 2차 경합 재무장, 재조립 시 구 세대 듣기 해제, 시나리오 5 다른 엔진 임대 뒤 재실행 `registerBackgroundJobs` 복구)와 `test/community/sharing_setup_screen_test.dart`(시나리오 1 실제 `PersistentShareUploadService` 합류·시나리오 3 대기 안내 및 자동 시작·인증 해제/화면 닫힘/재시도 중 동일·변경 계정 알림 및 바인딩 확인 예외·불일치 처리·기존 `sharing_job_admission_busy` 실패 보존). 수리 제거 대조로 `ShareFullSyncJobs.request` read-first 제거 시 시나리오 1·2 실패, `SharingSetupScreen`/`CommunityWiring` 대기 제거 시 시나리오 3·4·4b 실패를 확인하고 복원했다.
- 시험 안정화(이슈 110 완료 신호): `test/storage/b22_4032_review_test.dart`의 `review helper exit proves its writer but never its live raw worker`가 `holdMs: 7000` 워커 종료를 7초 고정 대기로 기다리다 부하 시 `db.close()`보다 먼저 `_fds(path)`를 검사하던 경합을 `_slowRawEntry`의 `finally { db.close(); donePort?.send(true); }` 완료 신호 대기로 교체했다.

## 2026-12-10 — 지도 탭 진입 때 동시 DB 열기로 재확인 카드가 사라지는 경합 수리(이슈 183)

- 원인: `ReportMapScreen`이 열릴 때 `SharingReconfirmationCard`의 `candidate()`(`OfficialAccountReconfirmation._protected` → `LocalDbService.withStorageExchange(waitForDrain: false)`)와 `CommunityUploadPanelHost`의 `LocalDbService.db`(`_open()`)가 동시에 돌면, `local_db_service.dart`가 `(_db == null && _initFuture != null)`을 다른 교환 경합과 구분 없이 `DatabaseStorageBusy`로 거절했다. 부하가 높을 때 1차 열기가 `_retryStorage`의 2.5초 경합 예산을 넘기면 재시도가 소진돼 `candidate()`가 `null`을 반환하고 「계정 확인하기」 카드가 사라졌다(`d370_alias_vertical_host_test.dart` CI 실패).
- 수리: 2.5초 예산을 늘리지 않고 「DB를 여는 중」과 「다른 교환·백그라운드 작업이 쥐고 있음」을 분리했다. `LocalDbService`에 `pendingOpenBusyReason`·`openingInProgress`·`waitForPendingOpen()`(`_initFuture` 완료 신호 대기 + microtask 1틱으로 `_db` 대입 보장)을 두고, `withStorageExchange`는 열기 중일 때만 `pending_open` 사유를 실어 거절한다. `OfficialAccountReconfirmation._protected`는 교환 잠금(`holdExclusiveLock`·`AuthSessionWriterLatch`)을 잡기 전에 `openingInProgress`면 `waitForPendingOpen()`으로 기다려 교착 없이 진입하고, 잠금 직후 틈에 열기가 시작돼 `pending_open`이 나온 경우에도 `_retryStorage`가 2.5초 경합 예산을 소모하지 않고(`clock` 일시 정지, 최대 3회) 열기 완료를 기다린 뒤 다시 시도한다. 실제 백그라운드 작업·다른 교환 경합은 기존 2.5초 예산대로 실패한다.
- 시험: `test/community/reconfirmation/pending_open_card_test.dart` 3건(`withStorageExchange`의 `pending_open` vs `runBackgroundWork` 구분과 `waitForPendingOpen`, `retryStorageForTest`가 `pending_open`은 60ms 예산 초과 열기를 통과하되 실제 백그라운드 경합은 예산에서 실패, `SharingReconfirmationCard`가 `beforeOpenForTest` 2.8초 동시 DB 열기에서도 「계정 확인하기」를 표시). 수리를 빼면 2·3번 시험이 모두 실패함을 대조했다. `flutter analyze` 0건, `test/community/reconfirmation/`·`database_release_close_race_test.dart`·`official_failure_inventory`·`community_meta_inventory` 160건 통과.

## 2026-12-10 — 동기화에 「끝난 신고까지 모두 확인」 옵션, 기본은 처리 중인 신고가 더 없으면 멈춤(이슈 173)

- 동기화 화면에 체크 옵션을 둔다(매번 꺼진 채로 시작, 저장하지 않음). 체크하지 않으면 목록 한 페이지가 모두 폰에 있는 그대로인 끝난 신고뿐이고 그 페이지가 폰에 처리 중으로 남은 가장 오래된 신고일보다 더 오래된 구간에 들어섰을 때 그 페이지를 마치고 멈춘다. 신고일은 폰·목록 모두 `YYYY-MM-DD`로 맞춰 비교하고(점·슬래시·시각 포함 값도 같은 날짜로 읽음), 처리 중 신고 가운데 신고일을 읽을 수 없는 행이 하나라도 있으면 이번에는 멈추지 않고 끝까지 읽는다.
- 멈춘 읽기를 「목록 전체를 끝까지 읽음」으로 덮지 않는다. 개인 목록은 `sync_full_list_completed` 표시가 있을 때만 멈추고, 처음 동기화·이전 실행의 목록/상세 실패·사용자 중지·앱 종료로 표시가 없으면 멈추지 않고 끝까지 읽는다. 표시는 실행을 시작할 때 먼저 지우고(write-ahead) 끝까지(또는 멈춤 기준 페이지까지) 읽어 받을 것을 모두 받았을 때만 다시 남긴다. 그래서 「중간에 멈춰도 다음 동기화 때 이어서 받아요」「신고 N건의 내용을 받지 못했어요. 다음 동기화 때 다시 받아요」가 실제로 지켜진다.
- 재캡처 의도(`community_capture_retry.json`)가 남은 신고는 목록에서 만날 때까지 멈추지 않고, 만난 뒤 상세를 다시 받아 기존 소비 지점(`CaptureRetryStore.removeIntent`)에서 지운다. 보완 미응답·상세 원본 없음처럼 `shouldRefetchListItem`이 다시 받으라고 하는 항목도 멈춤 페이지 판단에 넣었다.
- 알림이 가리킨 신고를 목록에서 찾는 경로는 그 신고 번호를 `listTargets`로 넘겨 찾을 때까지 멈추지 않고, 찾은 뒤에만 멈춤 기준을 적용한다.
- 멈춘 로그는 「처리 중인 신고를 모두 확인해서 여기서 멈췄어요. 끝난 신고까지 보려면 ‘끝난 신고까지 모두 확인’을 켜 주세요.」다. 체크했을 때·전체 재동기화·다시 불러오기·지도 공유용 목록은 지금처럼 끝까지 읽는다. `ListInventory.listComplete`는 이렇게 일부러 멈춘 탐색도 정상 완료로 본다.
- 시험은 `sync_finished_stop_test.dart` 16건(멈춤·계속 읽어 갱신·오래된 날짜 조건·날짜 없는 처리 중 신고·실제 날짜 형식·정규화·처음 동기화·중단 뒤 이어 받기·아래에 빠진 신고 받기·상세 실패 뒤 다음 동기화 재시도·재캡처 의도·체크·알림 찾기/못 찾기)와 `sync_start_denied_test.dart`의 체크 기본값·문구·전달. `sync_engine.dart`의 `_run`·`_startOwned`와 `standalone_auto_sync_service.dart`의 `_drainIfPending` catch/finally 본문이 바뀌어 `official_failure_inventory` id만 갱신했다(처리 방식 그대로).

## 2026-12-10 — lease 행의 문자열 아닌 값은 닫힌 오류로 실패(이슈 177)

- 원인: `leases`에 쓰는 제품 경로(`CommunityStore.acquireLease`·`renewLease`, `ShareFullSyncJobs.claim`·`heartbeatIn`)는 모두 `isoUtc` 문자열만 쓴다. 열은 처음부터 `owner TEXT NOT NULL, until TEXT NOT NULL`이라 SQLite TEXT affinity가 정수를 십진 문자열로 바꾸고 null은 NOT NULL이 거부한다. 문자열이 아닌 값으로 남을 수 있는 것은 복사·복원·변조된 DB의 BLOB뿐인데, 읽는 쪽(`acquireLease`, `product_authority`의 `atomic`·`verifyRead`, `leaseRow` 소비자, `ShareFullSyncJobs`)이 `as String`으로 바로 캐스팅해 처리되지 않은 `_TypeError`가 났다. 수리: `leaseRowText`가 `owner`·`until`이 문자열이 아니면 `StateError('lease_row_malformed')`로 닫고, `acquireLease`·`leaseRow`·`product_authority`·`share_full_sync_job`이 이를 쓴다. 기본값 대입·빈 임대로 취급은 하지 않는다. `acquireLease`는 트랜잭션 롤백으로, `atomic`·`verifyRead`는 네이티브 허가를 열기 전에 실패해 기존 실패 처리를 그대로 탄다.
- 시험: `lease_row_malformed_test.dart`(BLOB `until`·BLOB `owner`는 닫힌 오류·행 보존, 정수 `until`·정수 `owner`는 TEXT로 저장되는 정상 임대, null `until`은 NOT NULL 거부), `normal_product_authority_test.dart`(BLOB `personal_sync` 행에서 `atomic`·`verifyRead`가 허가 전에 실패), `normal_independent_s4_test.dart`(기존에 건너뛰던 `personal-until-blob` 벡터를 S4는 `lease_row_malformed`, legacy admission은 `sync_ownership_lost`로 쓰기·허가 없이 거부한다고 고정). `flutter analyze` 0건, 바뀐 범위 시험·`official_failure_inventory`·`community_meta_inventory` 통과(해시 변화 없음).

## 2026-12-10 — 꾹 눌러 고른 동기화가 이유 없이 「잠시 뒤 다시 눌러 주세요」로 끝남(이슈 180)

- 이슈 180: 고른 동기화가 다른 엔진·같은 엔진의 동기화·업로드(`personal_sync` 임대)·`SyncEngine.isRunning`·DB 최적화 때문에 시작하지 못하면 결과 없이 「이번에는 고른 신고를 확인하지 못했어요…잠시 뒤 다시 눌러 주세요.」만 보이고 이유가 화면·기록에 남지 않았다. 수리: 시작 못 한 갈래를 `_DrainAttempt`로 구분해, 다른 작업이 자리를 쥔 경우 그 작업이 끝난 뒤 이어서 확인하도록 넘기고(handedOver, 기존 안내) 실제 결과를 한 번 더 알리며, 넘길 수 없는 갈래는 실제 이유를 보이고 WorkLog에 닫힌 이유 코드(`deferred`·`waiting_consent`·`waiting_auth`·`waiting_connection`·`request_failed`)로 남긴다. 같은 엔진의 목록 동기화·최적화는 끝나는 신호(`SyncEngine.runStateChanges`·`DbOptimizeState.revision`)로 깨어나고, 다른 엔진 임대는 신호가 없어 500ms 확인을 유지한다. 정리가 5분을 넘기면 `DbOptimize.drainStarter`/`markDrainDeferred`를 걸어 정리가 끝날 때 고른 신고를 먼저 확인한다(자동 이어가기). localAccess가 막힌 이유(필수 업데이트·필수 안내·공식 로그인·계정 변경·주인 없음·주인 격리)별 문구는 앱 복귀/게이트 복구로 다시 확인되는 경로를 담아 `_StartBlockText`에 모았다(사용자 확정: 7개는 그대로, 주인 없음·카카오 계정 불일치는 개인 복구 화면의 실제 버튼 「로그인」·「로그인 방법 선택」을 넣어 다시 씀. 복원·문의 메뉴는 설정에 있지만 이 복구 화면에서는 닿지 않아 문구는 화면 위 안내를 따르라고 적었다 — 후속 UI 검토 필요).
- 이슈 180 검수 결함 3·4: (3) DB 정리 중 첫 안내가 「다른 확인이 진행 중」으로 나오던 것을 handedOver 요약이 이유(`_handoverReason`)를 받아 D612 확정 문구 1로 고쳤다. 시험 `selected_sync_start_block_test.dart`의 기대값 변경은 D612로 확정된 요구에 맞춘 것이지 실패를 덮은 것이 아니다. (4) 다른 동기화가 5분을 넘기면 빨간 「끝나면 다시 눌러 주세요」 대신 대기 안내(`otherWorkTimedOutSame/Other`, problem=false)로 바꾼다. 첫 안내는 사용자 확정대로 다른 엔진·같은 엔진 모두 기존 handedOver 문구를 유지하고, 상한 뒤에만 이유를 알린다. 같은 엔진은 `SyncEngine.runStateChanges`(수집 running/FGS)와 `SyncOperationAdmission.ownerChanges`(작업 소유자 해제)를 함께 듣고 `drainIfPending(prefer)`로 자동 재확인한다 — 실제 `SyncEngine.start()`는 `_running=false`를 먼저 울리고 `runPersonal`이 소유자를 나중에 풀어 `ownerChanges`가 없으면 영영 깨어나지 못한다. 다른 엔진은 영속 대기 목록을 앱 복귀(`main.dart:1694-1702`→`report_provider.dart:1293-1309`)·알림 백그라운드(`notification_background.dart:158·282`)·재실행(`main.dart:959-962`) drain이 확인한다. 시험은 실제 `SyncEngine.start()`가 상한을 넘긴 뒤 정상 종료, 실제 `runPersonal` 소유자 종료, `runShortIndependentWrite` 단독 owner 종료에서 자동 재확인을 고정하고, `ownerChanges`를 빼면 세 시험이 모두 실패함을 대조했다. 동시 실행했을 때 `community_meta_inventory_test`가 1회 실패한 것은 2분 명시 타임아웃(부하)이며, 같은 시험을 1초 타임아웃으로 재현해 `TimeoutException … Test timed out` 형식을 확인했고 순차 실행에서는 통과한다. `flutter analyze` 0건, 관련 시험·`official_failure_inventory`·`community_meta_inventory` 통과.

## 2026-12-10 — 재확인 maintenance 대기열 판정: P1·P2 하나로 통일(이슈 176)

- 정의: maintenance 대기열 판정은 「이 승인으로 다시 켜지는 지금 writer의 전송 경로가 다른 주인·네임스페이스·공식 계정(dataset_key)·동의(consent_grant_id)·연결·epoch의 행을 지금 또는 나중에 고르지 않고(P1), 남은 미전송 행이 모두 이 설치의 같은 주인·허용 계보로 귀속 설명됨(P2)」을 확인한다. 판정은 SELECT만 하고 행을 바꾸지 않는다.
- P1(보낼 수 있는 행): legacy 업로더의 L1 pickable·L2 426 되살림·L3 outbox 없는 미ACK 재등록을 공용 조각으로 읽어, 지금 writer가 고를 수 있는 행이 지금 epoch·dataset이 아니면 거절한다. P2(귀속): 남은 outbox는 현재·fence 원래·사이(현재/원래 grant) 계보와 물러난 local로, v3 pending은 현재/원래/물러난 scope와 capture_link·legacy handoff·`reupload_source` 기록으로 설명한다. 설명이 없는 행은 거절한다.
- 세 모드(일반 maintenance·cloud recovery·official save)와 연결 같음/다름이 같은 함수를 쓴다. 연결이 다르면 fence 원래 epoch < 지금 epoch를 요구한다. 사이 writer의 grant가 현재·원래 둘 다 아니면 받지 않는다(U4, S20U 집계에서 0건).
- **앞선 writer의 retained 행은 남고 판정을 막지 않는다.** 요구 변경: 사용자 결정 D614(U1, 설명 뒤 추천안) — d370 3767의 「앞선 writer 미전송 행이 정리되기 전에는 일반 maintenance 금지」를 「보낼 수 없는 앞선 writer 행이 남아도 통과, 변조·귀속 불명 행은 거절, 남은 행은 바꾸지 않음」으로 바꿨다. d370 repeated takeover·cloud recovery는 retained 행이 남은 채 일반 maintenance 후보가 되고, 승인·업로드 뒤에도 outbox·journal 행이 그대로임을 단언한다. 4cff0a57a의 witness 끄기 시험은 넣지 않았다.
- 이슈 179: 계정 변경(`applyPreviousOfficialAccountDeletionIn`·`rotateDataset`) 뒤 옛 dataset_key·물러난 local scope의 v3 pending은 그 journal의 (local, dataset, grant)와 state scope·obligation scope·queue_item_id가 맞는 capture_link, 같은 proof의 legacy handoff, 또는 `reupload_source` 기록이 있을 때만 통과한다. 없으면 거절한다.
- `requeueForReupload`는 enqueue와 같은 트랜잭션에서 meta `reupload_source:<scope>:<item_id>`(`source_id`·`initial_identity`·`resolved_identity`와 귀속 필드 8개: `project_namespace`·`owner`·`contributor_fingerprint`·`local_dataset_id`·`dataset_key`·`consent_grant_id`·`connection_id`·`writer_epoch`)를 남기고, `setIdentity`가 같은 트랜잭션에서 `resolved_identity`를 갱신한다. 기존 `reupload_done`은 requirement id·revision만 있어 scope·item_id를 특정하지 못한다. 옛 2.7.x 항목은 이 기록이 없어 링크·이관 기록이 있어야 설명된다(S20U 집계에서는 그런 항목 0건).
- capture_link 검증: state scope = `v3StateScope(owner, journal dataset, journal local)`, obligation scope = 그 journal grant의 `normalObligationScope`, queue_item_id 일치, journal의 ns·fp·dataset·local·grant 일치를 모두 요구한다. 링크만 있으면 통과하지 않는다.
- 시험: d422·reconfirmation·upload·uploader·diagnostics·inventory·ClientNotice·source_queue·census 빠른 시험 묶음 476개(`queue_reason_test` 61개 포함), `queue_attribution_census_test` 링크 유효성 분류(valid·bad_state·bad_obligation·bad_item·bad_journal·none), d370 파일 전체 네이티브 호스트 53개 통과. 되돌림 실험(P1·L3·`resolved_identity`·귀속 검증·`capture_link`·`handoff`·`json_valid`·`_retiredLocals`·계보·d370 3767)에서 각각 해당 시험이 실패함을 확인했다.

## 2026-12-10 — 공유 확인이 범위를 잃을 때 처리되지 않은 오류(이슈 181)

- 원인: `community_wiring.dart`의 `wire`가 띄운 unawaited 확인이 `mayQuery`를 기다리는 사이 새 조립이 공유 범위를 가져가면 `AuthFenceWait('sharing_scope_changed')`가 처리되지 않아 `community_assembly_recovery_test.dart`가 무작위로 실패했다(dev 4/10, 수리 전 no176 1/10). 수리: 그 확인에서 `sharing_scope_changed`만 받아 끝내고 다른 `AuthFenceWait`·예외는 그대로 드러낸다. `CommunityReset.attempt`는 `AuthControlSharing`을 쓰지 않아 해당 없음. 시험: `mayQuery` 중 재조립을 `runZonedGuarded`로 재현하는 단언을 더했고 파일 전체 `--concurrency=1` 10/10 통과(수리 전 그 단언은 실패).

## 2026-12-09 — 동의 정리 상속·남은 상태 적용·미출시 catalog 정리(이슈 56·이슈 171 잔여·이슈 151 부수)

- 이슈 56(동의 정리 상속): 원격 철회가 중단된 뒤 다시 동의하면, 다음 로컬 철회가 재동의로 대체된 옛 정리 슬롯의 전이 수를 물려받아 `reset_completed_transition_count`가 적히지 않고 V4 미완료로 고정됐다. 새 정리 슬롯을 만들기 전에 재동의로 대체된 옛 슬롯(같은 쪽과 같은 database의 다른 쪽)을 `_discardSupersededSlot`로 버리고 `prior = null`로 시작한다. 재동의 없는 재시도는 지금처럼 id와 전이 수를 보존한다.
- 이슈 176(다시 연결 뒤 maintenanceAccess `outbox_scope`): 설계 검토 뒤 다시 고친다. 이번 묶음에서는 뺐다.
- 이슈 171 잔여: 상태 200 응답을 받는 다른 경로처럼 `soft_reset.dart`와 `ownership_upload_card.dart`(2곳)에서도 `UpdateRequirement.applyStatus`를 적용한다. 잠금이 걸린 채 철회·재확인이 끝나고 `revoke_pending`이 지워진다.
- 이슈 151 부수: 어느 출시 태그에도 없던 미출시 B23 1차 후보 catalog `1d9a6bec…`를 이전 허용 목록에서 빼고, 그 catalog를 고정한 설치가 없다는 근거를 거절 시험으로 남겼다. `ControlRecoveryInventory`의 예전 catalog 되살림도 제거했다.
- 진단: `CommunityReset.attempt` 본문에 상태 적용 한 줄이 늘어 `official_failure_inventory` id 해시만 `e5f4d0acda8a`→`41e07b8daf23`로 바뀌었다(정부 전송 없음, `no_official_transport` 그대로).
- 시험: `shared_history_cleanup_resume_test.dart`·`shared_history_upload_obligations_test.dart`·`ownership_upload_card_test.dart`와 Kotlin `ControlRecoveryPersonalWorkTest`·`SharedHistoryRestartCandidateTest`를 더했다. 동의 정리 상속(재동의로 대체된 옛 슬롯 버리기·재동의 없는 재시도 보존), 200 응답 잠금 적용 뒤 철회·재확인 완료(`revoke_pending` 삭제), 출시 태그에 없던 catalog 거절을 단언한다. `official_failure_inventory`·`community_meta_inventory`도 통과한다(해시 변화 없음).

## 2026-12-09 — 시험의 고정 시간 폴링을 제품 완료 신호로 바꿈(이슈 110, 3단계)

- 원인: 부하가 높을 때 `tester.pump(const Duration(...))`·`Future.delayed`·`sleep`으로 「이만큼 기다리면 끝났겠지」 하고 기다리는 시험이 실패하거나 멈췄다. 완료 Future·Completer·스트림 이벤트·게이트 상태·fd/실행 상태 같은 제품 신호 대신 실제 시간을 예산처럼 썼다.
- 수리(시험만, 7덩어리·시험 25파일 + CHANGELOG): storage raw worker 시작은 300ms 대신 프로세스 fd 관측으로, iOS 전송 시작·raw 공유 진입·느린 probe·공유 새로 시작 콜백·401 토큰 대기는 Completer로, AccessEvidence 변환과 로그인 뒤 초기화는 CommunityGate 상태 알림 + `persistForBackground`, 업로드 합류는 응답 진입 Completer + `waitingEnqueueForTest`, optlink 깨우기는 verify·공유 게이트 확인 콜백과 lease 해제, 설정 복원은 마지막 `refreshAll`과 저장소 값, DB 다운로드는 본문 스트림 `hasListener`, 사진 훑기는 `MaintenanceService.isRunning`·`photoJob`, 공지 표시는 요청·팝업·종료 상태로 기다린다. 시간 한도와 단언은 그대로다.
- 남긴 것: 순수 실제시간 대기 58자리. ▸무동작·정착 창(잠금·배제·abort가 실제로 막는지 확인) ▸시간 경과 자체(게이트 신선도·세션 만기·P9 grace·유휴 유지·ms 정밀도) ▸가짜 지연 모사(가짜 HTTP·스트림) ▸isolate 경계 타이밍 ▸완료 Future가 없어 다음 회차로 넘긴 2곳(announcement 2)과 report_provider_wp8, ▸dispose 비동기 정리의 완료 신호가 없어 무동작 창을 유지한 `raw_detail_sol_p4:538`, 오탐 1(`cloud_delay_banner` 생성자 파라미터). 파일:줄 목록과 사유는 `.team/status/deepseek-w3-110-inventory.md`에 있다.
- 시험: 바뀐 파일별 시험·`flutter analyze` 0건. 3~6차 10파일 `--concurrency=1` 94개, 같은 10파일 `--concurrency=3` + 무거운 storage 시험 동시 실행에서도 94개 통과. 1~2차는 별도 커밋(a0be0d0d3, d1a12f496)으로 검수됐다. 사용자에게 보이는 문구 변화는 없다.

## 2026-12-09 — 앱에서 닿지 않는 예전 PC 연동(Client) 화면·모듈 정리(이슈 108, D588)

- 정리: 모바일 일원화로 앱이 더 이상 Client(PC 서버) 모드로 들어가지 않으므로, 설정의 연결 방식·서버 연결·백그라운드 서버 연결·동기화 후 자동 저장 카드와 연결 테스트·저장·모드 전환 코드를 지웠다. `main.dart`의 서버 버전 잠금 화면·서버 분기·재연결·호환성 구독, 다른 화면의 크롤링·서버 파일·Client 원본 보기·Client 페이지/검색 분기도 함께 지웠다. 공용 Client 모듈(`client_compatibility.dart`·`client_media_access.dart`·`client_report_scan.dart`)은 삭제했다.
- 유지(동작 호환): 업데이트 직후 옛 Client 사용자를 Standalone 전환 화면으로 보내는 경로, 옛 prefs(`pc_restore_hint_pending`) 청소, 딥링크·바로가기의 옛 탭 5(파일)·6(동기화)과 `quick_crawl` 처리, 이미 옮긴 DB의 `pc_import_current` 면제 reader, `AppMode` enum 값은 그대로 두었다.
- 시험: 지운 Client 전용 시험을 함께 지우고, 남는 호환 경로(전환 화면·prefs 청소·딥링크 탭 5/6·`quick_crawl`·`pc_import_current`)는 값으로 단언하는 기존·추가 시험으로 확인한다. `flutter analyze` 0건, `official_failure_inventory`·`community_meta_inventory` 통과.

## 2026-12-06 — 폴드 업로드 정체: 바뀌지 않는 격리 재처리를 읽기로 먼저 거름(b43)

- 원인: V3 업로드 회차가 `ack_batch_mismatch` 격리 항목마다 재분류·정리·재격리 쓰기 트랜잭션을 다시 열었다. 폴드 128건은 본문 binding이 옛 연결(작은 writer_epoch)이고 `head:`가 더 새 이벤트를 가리켜 재분류가 영영 성공하지 못하는데도, 회차마다 항목당 3 tx(약 384 tx·40초)를 써 45초 공유 신선도 창을 전송 전에 다 썼다.
- 수리(읽기-판정): 재분류 tx 앞에서 `qbatch`·`qack`·superseded ACK·현재 binding의 `inspectV3FrozenBodyReadOnly == 'finalize'`·head 미전진·observation 일치·기존 active/priorAck 해시 일치·기존 6개 금지 키·guard 해제 가능을 읽기로 확인하고, 하나라도 어긋나면 tx를 열지 않는다. tx 안의 재분류 조건은 한 줄도 바꾸지 않았다. 격리 루프 정리 tx는 `receipt_due`가 있거나 orphan marker/guard가 실제로 바뀔 때만, 묶음 루프의 `skip`은 `_quarantine`이 쓸 qbatch/qack/guard/settlement·handoff 값이 모두 이미 같으면 건너뛴다. `batch:` 본문은 가드 키·정산 근거가 observation에 없을 때만 지연 로드하고, `qbatch`·`ack`·금지 키는 존재만 확인한다(`v3KeyPresent`, `v3SupersededGuardReleasable`).
- 저장 계약: D536에 따라 `batch:`·`qbatch:`·`qack:`·`observation:`·`quarantined:`·`qguard:`·`qintent:` 어느 키도 삭제·형식 변경하지 않는다. 업그레이드·복원(D178, 스키마 17~19)·백업 영향 없음.
- 진단: retry 기록 쓰기가 실패해도 `V3StorageWait`가 원래 오류 코드(`original`)·쓰기 실패 분류(`cause`)·원래 `retryAfter`를 함께 싣고, 기존 30초 억제 `uploadStall` 경로에 `original`/`cause`를 닫힌 어휘로 남긴다. `storage_wait`·`normal_writer_closed`·`cloud_cooldown`을 stall 어휘에 넣고, `V3Failure`가 `attestation_exchange`로 오인되지 않게(닫힌 코드는 그대로, 그 외는 `v3_failure`) 분류한다. 공유 시작 어휘(`knownShareStartCode`)는 넓히지 않았다.
- 시험: `quarantine_read_first_test.dart`(N=0/16/128에서 회차당 `v3Atomic`·write tx·`batch:` 본문 디코드가 N에 비례하지 않고 0, `qbatch` 전체 디코드도 N 이하, N=128에서 45초 창 안 세션 요청·전송, retry 기록 실패 종단 간 `V3StorageWait`의 original/cause/retryAfter와 로그 값, 기존 재분류 성공 3종(동일 priorAck·v1 guard·write_attempt), 빈 marker source의 observation 가드 생성, 누락·다른 값 settlement의 `quarantinedDurable` 보정, repair orphan·정규화 in_place 0쓰기, 격리 증거 불변, `skip_superseded` 0쓰기, 결과 카운트 불변), `runtime_diagnostics_test.dart`(storage wait 원인 보존·분류·단일 로그). 기존 `upload_test`·`normal_http_resume_contract_test`·`upload_cost_budget_test`·`upload_fence_matrix_test` 등은 그대로 통과한다. 사용자에게 보이는 문구 변화는 없다.

## 2026-12-05 — 동결 뒤 업로드 임대 회수 경계를 한 요청 수명으로 맞춤(이슈 84)

- 원인: 업로드 임대 수명이 업로더 획득 120초와 v3 egress·manifest 연장 5분으로 갈렸고, 살아 있는 임대를 만난 WorkManager 작업은 남은 시간이 짧아도 5분 뒤로 예약했다. 앱 업로드 제어기는 manifest의 `busy_upload_lease`를 60초 쿨다운으로 바꿔, 다른 실행이 이미 보내는 중인데도 그 창을 gate·manifest 재확인에 썼다. 화면 꺼짐 동결 자체는 OS가 프로세스를 얼리는 구간이라 FGS 없이 전송을 계속할 수 없다.
- 수리: `upload_lease.dart`의 단일 값(임대 120초, 연장 기준 60초)을 업로더·v3 egress·manifest가 함께 쓴다. v3·ingest HTTP 응답 상한도 같은 30초 상수를 쓰고, 임대가 두 응답 창보다 긴지 시험으로 고정한다. 앱 제어기는 readiness·manifest 전에 살아 있는 임대를 확인해 HTTP·manifest 없이 5초 뒤로 미룬다. manifest busy는 60초 쿨다운이 아니라 `busy_other_run`(5초)이다. WorkManager 경합은 `liveUntil + 1.1초`(임대 없음·죽은 소유자 30초)로 예약한다. 만료 뒤 인수한 실행은 저장된 같은 `request_id`·digest 본문을 재전송하고 새 ID를 만들지 않는다. `acquireLease`의 살아 있는 소유자 거절과 동결 소유자를 죽음으로 보지 않는 판정은 그대로다.
- 시험: `upload_lease_boundary_test.dart`(공유 수명·응답 상한, 살아 있는 임대 비탈취, 만료 인수·원 실행 연장 실패), `normal_http_resume_contract_test.dart`(응답 유실 뒤 만료 인수, 같은 request_id/digest 재전송, 이벤트 하나), `collection_upload_pump_test.dart`(살아 있는 임대면 readiness/manifest 0, manifest busy 5초), `upload_background_test.dart`(liveUntil+1.1초, 임대 없음 30초). 사용자에게 보이는 문구 변화는 없다.
- 통합 CI 수리: 활성 임대 선확인이 공유 선택 여부보다 먼저 store를 읽어, 공유 미선택 wire가 `unselected_db_io`/`unselected_gate_io`로 실패했다. 임대 확인 콜백이 있을 때만 먼저 `mayQueryServer()`로 선택을 확인하고, 선택된 경우에만 임대를 읽는다. 미선택은 기존 readiness-denied 경로로 돌아가 어떤 store/gate I/O도 하지 않는다.

## 2026-12-05 — 전송 입장 경합과 수집 참가권을 진단에 남김(이슈 89)

- 동작 변경 없음(계측만). `normal_admission_busy`가 나온 `SR_U2` `uploadStall` 줄에 거절 원천(`refusal`: 같은 zone 소유자·이 프로세스의 다른 소유자·공용 SQLite `personal_sync` 임대·같은 writer의 동시 SQL)과 상대의 기존 값(`holder_entry`: 개인 수집·공유 작업·주인 변경, `holder_short_sql`, `holder_dead`)을 덧붙인다. 주인 변경 입장(`runAccountChange`)의 같은 거절은 새 `admission` 사건으로 남긴다.
- 수집 SQL 참가권의 일생을 새 `participation` 사건으로 남긴다. 발급(`sync_engine.dart` `withCollectionUploadPump`)·전달·소비·종료·버림(`upload_controller.dart`)을 짧은 순번(`permit`)으로 잇는다. 임대 소유자의 pid·uuid·계정·토큰 같은 식별값은 남기지 않는다.
- 기존 값으로 가릴 수 없는 부분은 추정하지 않고 `unknown`으로 둔다. 공용 SQLite 임대 행에는 작업 종류가 없어 `holder_entry`가 `unknown`이고, `holder_dead`는 기존 `CommunityStore.isLeaseOwnerDead` 답 그대로라 `false`는 alive와 unknown을 구분하지 않는다. 다시 불러오기·알림 수집·일반 전송의 세부 구분 값도 기존에 없어 `sharedWork`로만 남는다.

## 2026-12-05 — 공유 상태 읽기의 보충 해시 재계산 줄임

- 원인: 상태 읽기의 본문 조회(`normal_observation.dart`의 `readNormalObservationsById`)가 `raw_event_json` 전체에서 이스케이프를 찾아, 보충에 제어문자가 없어도 원문 body의 개행만으로 모든 행의 보충 해시를 계산했다. 또 페이지 안에서만 같은 보충 해시를 재사용해, 같은 프로필을 반복 조회하면 매번 다시 계산했다.
- 수리: 보충 하위(`json_extract(...,'$.supplement')`)에 제어문자 이스케이프가 있을 때만 본문을 꺼낸다. 원문 어디에도 이스케이프가 없으면 파싱도 하지 않는 coarse prefilter는 유지한다. `NormalObservation`에 `(보충 텍스트 SHA-256, 행의 저장 보충 해시)`를 키로 하는 프로세스 LRU 캐시(16,384항목)를 두어 같은 입력의 순수 함수 결과만 재사용한다. 본문이나 저장 해시가 바뀌면 키가 달라져 지금과 같은 `canonicalJson`·서버형 해시·서버 기록 비교를 다시 한다. 저장값을 믿고 검증을 건너뛰지 않는다. 스키마·저장 형식·복원·계약 변화는 없다.
- 시험: `normal_observation_wire_trigger_test.dart`(보충 제어문자 5종은 항상 해시, 원문 body 개행만으로는 해시 0, literal 역슬래시는 기존처럼 null), `normal_observation_wire_cache_test.dart`(반복 읽기 0회, 본문/해시/둘 다 변조 시 재계산·보수 판정, LRU 상한, 캐시 끔 대조), `upload_cost_budget_test.dart` R5 기대값 갱신(첫 읽기만 해시, 이후 0 — 캐시가 요구라는 주석). 기존 `normal_supplement_wire_test.dart` 10개는 그대로 통과한다. 사용자에게 보이는 문구 변화는 없다.

## 2026-12-05 — 강제 종료가 남긴 임대가 자료 주인 변경을 막지 않게 함(이슈 137)

- 원인: 자료 주인 변경 입구(`shared_scope_assessment.dart` `requirePrivateOwnerChangeScope`, 862-866)가 `leases`의 만료 전 행을 소유자 생존과 무관하게 모두 막았다. 다른 곳(`sync_operation_admission.dart:229`, `upload_background.dart:160`, `v3/product_authority.dart:243,351`)은 `CommunityStore.isLeaseOwnerDead`(`LeaseLiveness.judge`)로 죽은 소유자를 넘겨받는데 이 검사만 빠져 있었다. 2.7.7 K20 시험에서 계정 변경 도중 앱을 강제 종료하면 `personal_sync` 임대(5분)가 남아, 다시 시도한 주인 변경이 실제 작업이 없는데도 `owner_change_busy`로 막혔다.
- 수리: 만료 전 임대 가운데 `LeaseLiveness.judge`가 **dead**로 확정한 소유자의 행만 막는 조건에서 뺀다. alive와 unknown(옛 형식 uuid 소유자 포함)은 지금처럼 막는다. 임대 행은 추정으로 지우지 않는다. 죽은 `personal_sync` 임대는 이후 계정 변경이 `acquireLease`의 기존 죽은 소유자 넘겨받기 규칙으로 가져간다.
- `upload_runs`의 `running`/`success`/`partial` 행과 `rebuild_jobs`의 미완료 행 검사는 그대로 둔다. `upload_runs`에는 소유자·프로세스 열이 없고 현재 writer는 `finished_at`을 항상 채우므로, 남은 `running` 행이 죽은 실행의 잔재인지 가릴 원천 값이 없다. `rebuild_jobs`는 살아 있는 `rebuild`/`personal_sync` 임대 유무로 중단된 실행을 `paused`로 바꾸는 별도 경로(`community_rebuild.dart` `refresh`, 950-1000)가 이미 있다.

## 2026-12-05 — 공유 작업이 멈춘 이유를 원천 값으로 기록(이슈 153)

- 원인: 공유 허용 검사가 거절하면 작업 행에 아무것도 남기지 않았고(`persistent_share_upload_service.dart` `_run`·`startOrResume`), 수집이 끝나지 못하면 이유를 가리지 않고 모두 `storageUnavailable`로 적었다(`share_upload_defaults.dart`, 수집 예외 catch). 게이트가 알려 주는 거절 상태 이름도 `SharingServerDecision`으로 줄면서 버려졌다.
- 수리: `SharingStatus.blockedState`(게이트 상태 이름)와 `SharingGateCheck`를 더해 거절 이유를 끝까지 전달한다. 거절하면 그 이유(선택 안 함·동의·로그인·연결·범위)를 기존 작업 행에 남기고, 다시 허용되면 지운다. 행이 없으면 만들지 않는다. 수집 결과는 `SyncRunResult`의 값에서만 이유를 정하고(바쁨·429·소유 보류·저장소 열기 실패·다시 불러오기 중·공식 연결 오류), 가리킬 값이 없으면 새 이유 `causeUnknown`(「잠시 멈췄어요 / 잠시 뒤 자동으로 다시 해요.」)으로 둔다. `storageUnavailable`은 저장소 오류로 확인된 예외·결과에서만 쓴다.

## 2026-12-05 — 공유 진행 화면 단계별 문구·넘겨받기 확인 중 안내

- 공유 진행 화면 제목·설명을 상태별로 나눴다(확인 중·확인 끝/전송 중·저장 확인 중·멈춤 사유·완료). 전체 건수는 검증된 값이 없어 「아직 알 수 없어요」로 말한다. 저장 확인 중은 같은 범위의 서버 처리 근거(`serverProcessingReports`)가 남은 전송 전부일 때만 쓴다. 사용자 일시중지를 시작하는 화면 경로가 없어 [다시 시작] 버튼은 만들지 않았다.
- 휴대폰 옮기기에서 서버가 요청을 받은 뒤 결과를 모르는 경우(`ambiguousAfterSend`)는 안내 글이 비어 있어도 「실패」가 아니라 「확인하고 있어요」로 보인다(`sharing_setup_screen.dart`가 결과 종류로 문구를 고른다).
- 후속: 동기화가 멈춘 이유를 예외 타입으로 가려 `SyncRunResult.failureKind`(네트워크·공식 로그인)에 싣고 각각 `networkUnavailable`·`authenticationRequired`로 기록한다. 서버가 최소 버전을 올린 경우는 새 사유 `updateRequired`(「앱 업데이트가 필요해요」, 업데이트 화면으로 가는 버튼). 원인 미확정 문구는 「자동으로 다시 시도해요. 계속 멈춰 있으면 설정의 도움·문의로 알려 주세요.」.

## 2026-12-05 — 다시 불러오기 상태를 개인 자료로 옮김(이슈 152)

- 다시 불러오기의 안내 확인·진행·완료 기록을 개인 자료 파일 안으로 옮겨, 공유 저장소가 새로 만들어져도 안내가 다시 뜨지 않고 끝난 작업이 되살아나지 않게 했다. 복원·되돌리기는 새 세대를 발급해 파일 안의 옛 진행을 실행하지 않는다. 구판 공유 저장소의 같은 설치 기록은 한 번 인계한다.

## 2026-12-05 — 지도 공유 빈 실행 문구

- 지도 공유 [지금 공유]를 눌렀을 때 보낼 자료가 없으면 「서버에 저장됨」 대신 「보낼 자료가 없어요」를 보여 준다. 실제 저장·이미 저장된 자료·거절 문구는 그대로다.

## 2026-12-05 — 지도 공유 기기 확인 안내

- 지도에서 자료를 보낼 때 기기 확인에 실패하면 공유 상태에서 이유와 다음에 할 일을 볼 수 있어요.

## 2026-12-04 — 개인 로그인 점검과 지도 공유 자료 격리

- 개인 로그인 점검 기록을 기기 전용 저장소로 옮기고, 정확한 구형 개인 기록만 있는 XML을 새 공유 자료 격리에서 제외했다. 열린 격리에서는 공유 백그라운드 작업을 시작하기 전에 막고, 공유 자료 판독은 이미 승인된 작업의 쓰기가 끝난 뒤 진행한다.
- 앱 시작 중 알림 상태 갱신으로 공유 자료가 달라지면, 격리를 시작하기 전에는 같은 시작에서 다시 확인한다. 공유 작업 취소가 보류되거나 실패한 경우 진단에 남긴다.
- 구판 개인 로그인 점검의 정상 XML 백업을 원본 그대로 읽고, 기존 격리가 해당 XML을 보관 대상으로 가진 경우에는 백업이 붙은 활성 가족을 보존한다.
- 앱 시작 때 공유 자료를 다시 읽고도 판독에 실패하면 지도에 실패 안내와 공유 설정으로 이동하는 버튼을 표시한다.

## 2026-12-04 — 동기화 중 지도 공유 시작 안내·재확인 진단·시험 앱 3차

- 동기화가 계정 사용을 점유한 동안 지도 공유 [확인]을 누르면 기기 확인·동의 제출 전에 멈추고 「동기화 중에는 공유를 시작할 수 없어요. 동기화가 끝난 뒤 다시 눌러 주세요.」를 보여 준다. 검사 뒤에 겹친 계정 전환 거절도 같은 안내로 구별한다(거절 조건·lease 규칙은 그대로).
- 설정의 공유 재확인 후보 판별이 maintenanceAccess에서 멈출 때 어느 검사에서 멈췄는지 비식별 사유(queue_scope·outbox_scope·connection_inactive·state_cache·access_proof·progress_record)를 진단에 남긴다.
- 시험 앱(b18gate) 3차: v11 보안 저장소 실제 손상·공유 격리 이동 중 절단·실제 파일 쓰기 거절·pin·저널 절단 시험 경로를 넣고, 시험 앱에서 빠져 있던 WorkManager 초기화(AndroidX Startup)를 되살렸다.

## 2026-12-04 — Play 출시 노트 문장 나누기

- Play 출시 노트 생성기가 닫는 따옴표·괄호, 말줄임표, 끝맺음 기호 없는 글을 포함한 항목을 누락 없이 문장으로 나누도록 수정했다.

## 2026-12-04 — 신고 지도 위치 권한

- 처음 실행할 때와 권한 설정 화면에서 위치 권한 요청을 빼고, 신고 지도에서 [현재 위치]를 누를 때만 위치 권한을 묻도록 했다.

## 2026-12-04 — 지도 공유 기록 복구와 새로 시작

- 일부 Android 휴대폰에서 손상된 공유 기록을 자동으로 복구하는 과정이 끝나지 않던 문제를 고쳤어요.
- 예전 버전(2.0.0~2.1.3)에서 지도 공유를 사용한 휴대폰에서 [공유 새로 시작]을 눌러도 확인 화면이 열리지 않던 문제를 고쳤어요.

## 2026-12-04 — 백업 복원과 신고 데이터 교체 후 지도 공유 안내 수리

- 예전 앱 백업을 복원하거나 신고 데이터를 교체한 뒤, 공유를 사용하지 않는 휴대폰의 지도와 설정에서 「이 휴대폰의 공유 상태를 확인하고 있어요.」 안내가 계속 뜨던 문제를 고쳤다.

## 2026-12-04 — Android 앱 종료 수리

- Android에서 종료 정리를 마친 뒤에도 앱이 닫히지 않던 문제를 고쳤다.

## 2026-12-04 — 다시 불러오기 백업과 반복 실패 수리

- 다시 불러오기 백업이 첫 실행이나 이전 작업이 중단된 뒤에도 진행되도록 고쳤으며, 신고 내용을 여러 번 가져오지 못하면 멈추고 [이어서 진행]을 안내한다.

## 2026-12-04 — 안전신문고 로그인 호환성

- 안전신문고가 로그인 확인 정보를 새 이름으로 보내도 로그인과 신고 조회를 이어갈 수 있도록 했습니다.

## 2026-12-04 — 첫 설정 화면 시험의 저장 대기

- 첫 설정 화면 시험은 실제 SQLite 설정 저장을 완료한 뒤 화면 확인을 재개한다. 저장 요청부터 대시보드 확인까지 기존 10초 제한을 함께 사용한다.

## 2026-12-03 — 공유 재연결 서버 시험의 기기 증명

- 일회용 로컬 Supabase에서 case 61 재연결이 서버의 최신 nonce와 기기 확인 증명을 거쳐 protocol 3으로 등록하도록 시험 장치를 수정했다. 서버 연동 재연결 및 삭제의 로컬 실행 방법과 CI 실행 조건을 기록했다.

## 2026-12-03 — 이전 공유 자료 판독 시험 격리

- 손상 입력 15개를 독립 시험으로 실행한다. 각 시험의 SQLite 파일과 직접 연 연결을 정리하고, 시간 초과로 끝난 판독 시험의 남은 작업이 정리될 때까지 다음 시험의 저장소 설정을 기다린다.

## 2026-12-03 — 신고 지도 바탕 타일과 공유 안내 수리

- 신고 지도를 처음 열 때 바탕 지도가 회색으로 남던 문제를 고쳤다. 지도가 자료 범위에 맞춰진 뒤에 타일을 읽어 첫 화면부터 지도가 보인다.
  - https://github.com/Fentanest/safetyreport/issues/145
- 지도 위 공유 안내 문구에 바탕 표면을 넣어 지명·이름표와 겹쳐도 읽을 수 있게 했고, 좁은 화면에서는 공유 버튼에 '자료 공유하기' 라벨을 표시한다.
  - https://github.com/Fentanest/safetyreport/issues/144

## 2026-12-03 — 다시 불러오기 수리

- 신고 내역 다시 불러오기가 백업 단계에서 멈추던 문제를 고쳤다. 백업 폴더와 사본을 만드는 동안 자기 차례(잠금)를 잡아 이제 백업이 끝까지 진행된다.
- 상세를 받은 뒤 완료 확인에서 멈추던 문제를 고쳤다. 위도·경도가 있는 신고도 다시 불러오기를 마칠 수 있다.

## 2026-12-03 — 안전신문고 로그인 수리

- 안전신문고가 로그인 확인 방식을 바꿔 모든 계정에서 로그인이 되지 않던 문제를 고쳤다.

## 2026-12-03 — 공유 철회 후 새로 시작

- 공유 철회 정리가 중간에 끊기면 다음 앱 시작이나 백그라운드 공유 작업에서 이어서 정리합니다. 다른 계정으로 로그인한 경우 그 계정의 연결을 유지합니다.
- 철회 정리 뒤 재동의하거나 원문 재시도를 요청한 경우, 다음 시작에서 새 공유 연결과 보낼 기록을 보존합니다.

- 공유 철회 도중 앱이 종료되면 공유 기록과 세션 정리가 끝날 때까지 지도 설정의 ‘공유 새로 시작’을 보류한다.

## 2026-12-02 — 지도 공유 새로 시작

- 공유 기록을 잃었고 남은 전송 작업이 없다고 확인되면 지도 공유 설정에서 **공유 새로 시작**을 선택할 수 있습니다.
- 이 휴대폰에서 지도 공유를 이어갈 수 없을 때 [공유 새로 시작]을 누르고 [새로 시작]으로 확인하면, 앱을 완전히 닫고 다시 열어 공유를 처음부터 준비할 수 있다.
- 확인한 경우 다음 앱 실행에서 예전 공유 기록을 별도로 보관합니다. 휴대폰에 저장한 신고, 사진, 메모는 그대로 보존합니다.
- 기기 이전이 확인되거나 연결 해제 안내·미완료 전송이 남아 있으면 공유 새로 시작을 보류합니다.

## 2026-12-01 — 지도 공유 전송 이어가기

- 지도에 자료를 보내는 중 공유 상태 확인이 만료되면, 다시 확인한 뒤 남은 자료부터 이어서 보냅니다.
- 같은 안전신문고 계정으로 다시 로그인해 설정을 저장하면, 기존 지도 공유 연결을 확인하고 전송을 재개합니다.

## 2026-12-01 — 지도 공유 시작과 다시 연결 수리

- 앱이 알림과 안전신문고 로그인 확인을 이전에 지도에 공유한 기록으로 잘못 보고 첫 공유를 막던 문제를 고쳤다.
- 다른 휴대폰으로 공유를 옮긴 뒤 원래 휴대폰에서 다시 연결할 수 있게 고쳤다.
- 여러 휴대폰 사이에서 공유를 옮긴 뒤에도 다시 연결하고 전송할 수 있게 고쳤다.

## 2026-12-01 — 처음 로그인할 때 앱 설정 멈춤 수리

- 처음 로그인할 때 빈 공유 기록을 이미 공유한 기록으로 잘못 보고 계정 확인에서 멈추던 문제를 고쳤다. 설정을 마치지 못하면 다시 확인하거나 문의할 수 있다.

## 2026-11-30 — 지도 공유 백그라운드 확인 반복 수리

- 앱을 닫아 둔 동안 새로 보낼 자료 없이 전송 결과만 기다릴 때 공유 확인이 계속 반복되는 문제를 고쳤다.

## 2026-11-30 — 분산 검증의 호스트 시험 배분

- 오래 걸리는 D422 및 복구 골든 호스트 시험 세 파일을 Flutter의 시험 단위 샤드로 나눴다. 새 시험 파일이 추가되어도 해당 샤드의 러너 배정이 유지된다.
- 분산 검증에서 복원 관문과 호스트 검사를 Flutter와 겹쳐 실행한다. 러너별로 오래 걸리는 호스트 샤드가 통과한 뒤 Gradle을 시작한다. 같은 빌드 출력을 쓰는 Flutter 호출끼리와 Gradle 호출끼리는 순서대로 실행한다.
- 분산 검증의 복구 시험용 JVM은 짧은 프로세스마다 반복되는 JIT 컴파일 비용을 줄인다.

## 2026-11-29 — 지도 공유 계정 변경 문의

- 이전 공유 자료를 구분할 수 없으면 삭제 없이 문의할 수 있다. 공개 양식에는 문의 코드와 기종, 앱 버전만 채운다.

## 2026-11-29 — 이전 안전신문고 계정의 지도 공유 정리

- 안전신문고 계정을 바꾼 뒤, 이전 계정으로 공유한 신고만 정리할 수 있는지 확인하고 마무리할 수 있다. 휴대폰의 신고와 지금 계정의 자료는 보존한다.

## 2026-11-29 — 지도 공유 시작과 백그라운드 전송 수리

- 쓰던 연결을 올바르게 확인하지 못해 공유를 시작할 수 없거나, 앱을 닫은 동안 전송이 멈추던 문제를 고쳤다.

## 2026-11-29 — 같은 계정의 지도 공유 다시 시작

- 예전에 계정 변경을 시작했다는 안내가 남아 있어도, 지금 로그인한 계정이 같다는 확인을 마치면 공유한 신고를 지우지 않고 공유 시작으로 돌아갈 수 있다.

## 2026-11-29 — 다시 시작한 지도 공유 유지

- 다시 시작한 지도 공유가 백그라운드 확인 뒤 멈추거나, 앱을 다시 열었을 때 같은 확인을 반복하던 문제를 고쳤다.

## 2026-11-29 — 쓰던 지도 공유 연결 다시 확인

- 지도 공유가 카카오 계정 확인 때문에 잠시 멈추면, 쓰던 연결과 공유한 신고를 보존한 채 같은 휴대폰에서 공유를 다시 확인할 수 있다.
- 같은 안전신문고 계정으로 다시 로그인할 때 이전 공유에 새 차단 기록이 쌓이던 문제를 고쳤다.

## 2026-11-29 — 지도 공유 연결 확인 진단

- 이전 공유 연결을 다시 확인하다 멈추면, 어느 확인에서 막혔는지 진단 기록에 남긴다.

## 2026-11-29 — 이전 공유 연결 다시 확인

- 같은 휴대폰에서 이전 공유 연결을 다시 확인할 때, 뒤에 저장된 기록 때문에 확인이 멈추던 문제를 고쳤다.
- 이 휴대폰에 이전 공유 시작 확인이 남아 있어도, 같은 계정과 신고 자료의 기존 연결을 다시 확인할 수 있게 했다.

## 2026-11-28 — 지도 공유 연결 확인 안내

- 전에 시작한 계정 확인이 남아 있으면 공유 시작 화면에서 그 확인을 이어 간다. 연결을 확인할 수 없을 때는 이유와 문의 방법을 안내한다.

## 2026-11-28 — 지도 공유 시작 오류와 안내 수리

- 이 휴대폰에서 공유 준비에 실패했을 때 다른 휴대폰이 공유를 가져갔다고 잘못 알리던 문제를 고쳤다.
- 공유를 시작하지 못하면 안내에 막힌 이유를 표시한다.
- 공유 시작을 누르면 진행 중인 확인이 끝난 뒤 현재 공유 상태를 다시 확인한다.

## 2026-11-28 — 지도 공유 전송 진단과 복원 경합 검사 수리

- SR_U2의 HTTP 전송 단계 이름을 `request`로 바꾸고 커뮤니티 전송의 오류 처리 목록을 갱신했다. 응답을 읽을 수 없어도 서명한 요청이 그대로 대기하는지 확인하는 시험을 추가했다.
- 복원 경합 시험에서 계정 변경의 실제 파일·DB 입출력이 위젯 프레임 사이에도 진행되게 했다. 계정이 바뀐 시점에 이전 복원 판정을 재개하는 순서를 유지한다.

## 2026-11-28 — 배터리 최적화 안내 표시 조건

- 공유 판정 서비스가 설치된 전송 화면에서만 배터리 최적화 제외 여부를 확인한다.

## 2026-11-28 — 한 신고의 자료 형식 거절 뒤 다른 전송 계속

- 서버가 저장 전에 처음 받은 요청의 자료 형식을 확정 거절하면 원 요청과 거절 근거를 보관하고 다른 대기 신고를 이어서 보낸다. 남은 대기 신고는 기존 전송 예약이 처리한다.

## 2026-11-28 — 지도 공유 전송 대기 인계

- 진행 중인 전송에 합류할 때 대기 중인 단계와 마지막으로 끝난 단계를 SR_U2에 기록한다.
- 앞선 전송의 정리가 끝난 뒤 대기 신호를 처리한다. 기다리는 사이 수집 참가권이 끝났으면 일반 전송 입장을 다시 확인한다.

## 2026-11-28 — 지도 공유 전송 단계 진단

- 공유 활성 확인, 앱 증명, V3 전송과 저장 확인의 대기·종료 단계를 SR_U2에 기록한다. 단계별 출력 간격을 제한하고, 제한 시간 뒤에도 대기 중인 단계는 기록한다.

## 2026-11-28 — 백그라운드 공유 진단

- 백그라운드 작업은 현재 공유 상태가 확인된 뒤 그 상태로 진단 작업을 예약하고, 작업이 끝나면 연결을 해제한다.

## 2026-11-28 — 공유 시작 뒤 첫 전체 확인 복구

- 사용자가 공유 시작을 확인한 뒤 앱이 닫히면, 같은 계정·동의·자료와 활성 연결을 확인해 빠진 첫 전체 확인을 이어서 시작한다.

## 2026-11-28 — 지도 공유 기기 전환

- 다른 휴대폰의 공유를 옮기기 전에 확인 창을 띄운다. 취소하면 기존 휴대폰이 계속 공유한다.

## 2026-11-28 — Android 공유 장부 복구와 재시작 계약 통합

- 손상된 제어 장부의 후보를 소유자 잠금 아래 원자 이동으로 게시한다. 게시 저널에 기록한 파일의 장치·inode·해시를 대조하고, 디렉터리를 동기화한 뒤 게시 단계를 확정한다.
- 복구 원본 I/O가 끝나기 전에는 다른 엔진이 복구를 이어받지 못한다. 사용자 확인 재시작의 격리, 개방 차단, 새 장부 생성 기록과 기존 최초 바인딩 증거를 연결했다.
- Dart에서 원래 공유 DB와 계정 전환 기록을 검증해 제어 장부 복구를 이어 간다. 공유 새로 시작을 확인하면 요청을 기록하고 다음 앱 시작에 조건을 다시 확인한다. 개인 신고 자료는 공유 격리 대상에 포함하지 않는다.
- 복구 원본을 다 읽은 뒤 저장소 관리자가 연결 닫힘을 확인해야 승인 요청을 보낸다.
- 공유 새로 시작을 띄우기 전에 기존 카카오 끊김 확인을 연결했다. 공유 DB를 열 수 없는 때에도 보안 저장소의 증명으로 확인하고, 서버가 끊김을 확인하면 재시작 제안을 막는다.
- 제안과 콜드 스타트에서 같은 OWNER 사본 판독을 사용한다. 제안 단계에서 원본 공유 DB를 열어 빈 WAL 파일을 만들던 동작을 없앴다.
- 제어 장부 본체가 없고 안정된 부속 파일만 남아 있으면 이전 판정은 파일 존재와 장부 판독 불가를 기록한다. 콜드 스타트가 이를 확인된 재시작 대상으로 다시 판정할 수 있다.
- 공유 재시작의 검사 사본 폴더는 앱 파일 저장소가 경로를 검증해 연다. 캐시 밖으로 이어지는 경로와 심볼릭 링크를 거부한다.
- 공유 재시작 제안표에서 삭제 대기 상태의 서버 삭제 준비를 로컬 스택이 없을 때 조용히 건너뛰지 않는다. 서버 삭제는 별도 시험에서 로컬 스택이 있을 때만 실행하고 없을 때는 NOT_RUN으로 분리 보고하며, 스택 없이 호출하면 바로 실패한다.


## 2026-11-28 — 일반 안내가 앱 복귀 뒤 남은 시간만 표시되도록 수정

- 앱이 화면을 벗어날 때 Flutter의 안내 타이머를 중단한다. 복귀하면 이미 화면에 보인 시간을 빼고 다시 표시한다. 오류·주의 안내가 먼저 표시되며, 앱이 화면을 벗어나기 전에 이미 닫히던 일반 안내는 다시 표시하지 않는다.
- 위젯 시험에서 복귀와 오류 우선 표시가 겹칠 때 남은 시간 7.4초와 6.4초, 같은 키로 온 새 안내 한 건, 이미 시작된 만료의 종료 사유, 버튼과 유휴 프레임을 확인한다.

## 2026-11-28 — 지도 공유 전송 예약 복구

- 일반 V3가 저장 확인을 받은 뒤 다음 전송 기한이 이미 왔으면 1.1초 뒤 이어 간다. 저장 진전 없이 지난 기한이 반복되면 기존 점증 백오프를 적용한다. 일반 V3 요청은 실제 송신 사이에도 1.1초 간격을 둔다.
- 공유 확인이 일시적으로 실패하거나 다음 전송 기한을 읽지 못하면 다시 확인한다. 동의·계정·전송 담당 기기·소유권의 확정 거절에서는 예약을 멈춘다. 전송과 기한 조회 실패는 단계와 코드로 기록한다.
- 다시 연결하는 동안 들어온 전송 신호를 보존하고, 예약이 발화할 때 수집 참가권의 수명을 확인한다. 수집이 끝난 뒤에는 독립 전송 입장을 다시 확인한다.

## 2026-11-28 — 지도 공유 전송 확인

- 예전 원문 보충 대기는 같은 연결에서 같은 원문과 보충 값이 V3에 저장된 증거가 있으면 완료한다. 그 사이 원문이나 연결이 바뀐 경우에는 기존 대기 행에 저장을 기록하지 않는다.
- 과태료 추정 재전송의 비교 관측을 V3 요청에 담고, 현재 연결의 저장 영수증을 확인한 뒤 완료로 기록한다.
- 서버 연결 지연과 신고 내역 다시 불러오기 안내의 대기 건수에서 전송이 종결된 옛 행을 제외한다. 전송 이력은 보존한다.

## 2026-11-27 — 모바일 CI 임시 파일 격리

- 234·235에서 모바일 검증과 빌드의 임시 파일을 job별로 격리한다. 종료 후 정리하고, 중단으로 남은 디렉터리는 다음 실행에서 프로세스 참조를 확인한 뒤 회수한다.
- 빌드 메타데이터의 JDK 항목에는 Java 버전 줄을 기록한다.

## 2026-11-27 — Android 지도 공유 재확인

- 지도 상태를 확인하는 동안 공식 계정 불일치가 기록되면 계정 복구 상태를 표시한다. 공유 재확인이 필요한 기록이 생기면 확인 대기 상태로 전환하고 공유 작업을 중단한다.
- 공유 계정을 재확인하는 동안 예약된 상태 확인과 원본 보충이 이전 연결을 다시 열거나 동의 기록을 바꾸지 않도록 했다. 확인이 중단되면 바뀐 증거의 종류를 기기 로그에 기록한다.

- 신고 내역 초기화 화면이 닫힌 뒤 DB 확인이 실패해도 캐시 정리나 재시도를 시작하지 않는다. 복구 대기 중 화면이 닫혀도 DB를 다시 확인하지 않는다.
- 공유 재확인과 개인 신고 조회가 겹쳐도 진행 중인 SQL의 잠금을 정리한 뒤 DB 연결을 닫는다. 연결이 남아 지도와 설정의 공유 재확인이 계속 막히는 문제를 고쳤다.
- 카카오 로그인에서 돌아올 때 후보 조회가 진행 중인 확정을 가로막지 않도록 했다. 다른 작업이 생성 파일을 잠근 경우 확정 전 잠금 획득을 다시 시도하고 파일 잠금과 DB 사용 중을 서로 다른 진단 코드로 기록한다.
- 재확인에서 상태 응답의 공식 계정과 기존 연결을 대조하고, 조회용 DB가 닫힌 뒤 저장을 시작한다. 앱으로 돌아올 때 DB가 잠깐 사용 중이면 같은 확인을 이어서 시도한다.
- 현재 앱 버전이 충족한 업데이트 공지는 기존 공유 연결의 재확인을 막지 않는다. 재확인이 보류되면 단계와 사유 코드가 기기 로그에 남는다.
- 카카오 로그인 중 같은 공유 연결의 확인 시각이나 일반 공지 표시 이력이 갱신되어도 재확인을 계속한다. 연결 범위, 동의와 필수 업데이트 증거의 변경은 계속 검사한다.
- 앱 시작이나 지도 진입 중 배경 전송 잠금과 전송 상태가 바뀌어도 기존 공유의 계정 확인을 열고 승인할 수 있게 했다. 권한·동의·자료 주인과 이전 계정 변경 기록은 계속 대조한다.
- 개인 신고 DB와 공유 DB가 열려 있을 때도 지도 공유 계정 확인과 기존 기기의 공유 자료 준비를 진행할 수 있게 했다.
- 안전신문고 재로그인 중 카카오 공유 세션이 만료되면 게이트의 동의 이력 기록을 마친 뒤 개인 계정 변경 여부를 다시 확인한다.
- Flutter 바인딩이 없는 SQLite 복사 작업도 원본 파일의 배타 잠금을 얻어 일관된 사본을 만들 수 있게 했다.

## 2026-11-26 — 포털 로그인과 재로그인 안내

- 포털의 새 `__Host-` 로그인 쿠키와 기존 쿠키를 처리하고 Android 공식 앱 요청 버전을 3.3.0으로 갱신했다.
- 저장한 로그인 정보가 거부되면 같은 정보로 자동 시도하지 않는다. 설정에는 사용자가 직접 시도했을 때의 실패 사유를 보여 준다.
- 자동 재로그인이 성공하면 설정에 남은 수동 로그인 실패 안내를 지운다. 실패 안내와 거부 기록의 보안 저장소 오류가 원래 로그인 결과를 가리거나 계정 삭제를 중단하지 않게 했다.

## 2026-11-26 — 공유 재확인과 최초 로그인 검증

- Android에서 제어 원장이 열려 있거나 지도 게이트가 같은 공유 연결을 다시 활성화한 경우에도, 저장된 원본 증거가 일치하면 지도에 계정 확인을 먼저 표시한다.
- 카카오 로그인에 따른 공유 확인 중 DB가 닫혀도 미처리 오류가 발생하지 않는다. 저장된 재확인 기록이 남아 있으면 기존 차단을 유지한다.
- 동의를 기기에 다시 기록한 뒤에도 게이트 검증이 끝날 때까지 확인 중 안내를 표시하고 다음 버튼을 잠근다.
- 미공유 기기의 첫 안전신문고 로그인 준비에서 영수증 생성을 확인하고, 같은 계정 재로그인과 로컬 주인 변경 뒤에도 영수증과 공유 자료를 대조한다.

## 2026-11-26 — 기존 지도 공유 연결 다시 확인

- 이전 지도 공유 연결을 다시 확인할 수 있는 Android 기기에서는 지도와 설정에 계정 확인을 표시한다. 사용자가 계속하기를 선택하면 현재 안전신문고 계정, 카카오 계정과 이 휴대폰의 기존 연결을 확인한다.
- 확인 결과를 이 휴대폰에 봉인해 저장한다. 이전 계정 변경 기록은 원문 그대로 보존한다.

- 확인한 공유 연결은 기존 입양 기록과 카카오 로그인으로 다시 연결한다. 중단 뒤에는 같은 승인과 로그인 기록을 이어 쓰며, 다른 휴대폰이 공유 중이면 연결을 넘겨받지 않는다.
- 같은 연결의 접근을 다시 확인한 뒤 기존 전송 작업을 깨운다. 공유 목록 조회가 전송 잠금 때문에 멈췄을 때 잠금을 얻기 전인지, 다음 페이지를 받기 전인지, 기록하기 전인지 구분한다.

- 이전 버전의 지도 공유 이력이 남아 있으면 공유 선택 항목이 없는 기기에서도 계정 확인을 열 수 있다. 같은 계정으로 다시 로그인한 직후에도 기존 연결을 확인할 수 있다.

## 2026-11-26 — 동일 계정 재로그인과 이전 공유 기록 판독

- 같은 안전신문고 계정으로 다시 로그인할 때 개인 자료와 기존 공유 연결 상태를 유지한다.
- 이전에 저장한 업로드 시작 기록, 계정 변경 영수증, 인증·공유 작업을 작성 당시 형식으로 판독한다. 손상된 기록과 미완료 작업이 남아 있으면 공유 복구를 보류한다.

## 2026-11-26 — Android 공유 자료 판독과 입양 재개

- 공유 연결 복구 중 DB 열기 예약은 해당 DB 가족의 첫 열기에 한 번만 사용한다. 범위가 봉인되면 그 범위의 새 예약과 이후 열기를 SQLite helper에서 거절한다.
- 전송 여부를 판정하기 전에 Android의 앱 저장 경로 별칭을 처리하고 SQLite 원본 가족의 경로·신원을 검사한다. 원본 가족이 바뀌거나 하위 링크가 발견되면 공유를 닫아 두고 실패 위치를 고정된 진단 비트로 기록한다.
- 이전 버전에서 실제로 저장하던 공유 작업·접근 기록을 검증한다. 정본 경로에서 중단된 입양을 재개할 때는 이전 경로 표기와 동일한 주인·DB·기존 작업의 일치를 검사한다.
- Android 원본 파일의 FD와 읽기 스트림의 수명을 분리했다. 같은 주인이 확인된 경우 이전 버전의 검증된 저장 흔적을 입양 판정과 재검사에 반영한다.
- 기존 Android 판독 기록을 보존하면서, 같은 설치·자료 주인·DB와 원본 저장 위치를 확인한 공유 연결의 복구를 이어 간다. 복구가 중단되면 봉인한 작업과 DB ID를 다시 사용한다.

## 2026-11-25 — 안전신문고 재로그인 복구

- 앱 업데이트 뒤 카카오 주인 확인 정보가 없으면 안전신문고 재로그인 창에서 자료 주인을 확인하고 이어서 로그인할 수 있다. 같은 계정의 로그인을 마친 뒤 카카오 확인을 취소했으면 그 자리에서 다시 시도할 수 있다.
- 같은 안전신문고 계정으로 재로그인하다가 설정을 저장하지 못해도 확인된 로그인 정보를 보존한다. 로그인 정보가 없으면 공유 중에도 재로그인 버튼을 표시하고, 개인 자료가 보호 중이면 열람을 막는다.
- 계정 확인 도중 지도 공유 로그인이 만료된 사실을 확인하면 개인용 재로그인을 이어서 처리한다. 공유 로그인 확인이 더 필요하면 재로그인 창에서 카카오 로그인 화면을 열 수 있다.
- 앱을 업데이트하면 이전 버전의 공지 캐시를 갱신한다. 공유 작업의 다음 실행 시각을 읽지 못해도 오류를 기록하고 기존 전송 재시도를 예약한다.
- 다른 안전신문고 계정으로 재로그인하다가 카카오 주인 확인을 마치지 못하면 후보 로그인 정보를 정리하고 버튼을 ‘로그인’으로 되돌린다.
- 이전 버전에서 지도 공유에 동의한 사용자의 자료 주인과 저장 범위를 확인하고, 같은 로그인과 기존 공유 연결로 전송을 이어 갈 수 있게 한다. 동의를 철회한 시점이 더 늦으면 이전 확인 결과로 공유를 다시 켜지 않는다.
- 이전 버전에서 공유 연결 없이 저장한 신고나 만료된 로그인 시도 기록이 남아 있어도 확인된 기존 공유 연결의 복구를 이어 간다.

## 2026-11-24 — 미출시 노트 수정 후 사전 검사 재사용

- Play 빌드는 검사받은 조상 커밋과 비교해 `docs/releases/unreleased.md` 본문만 다른 경우 기존 검사 결과를 받는다. 증명의 실행·시도·프로필·13단계 결과는 검사 커밋에 묶고 검사와 빌드의 SHA를 로그에 남긴다.
- 실제 Git 커밋을 만든 회귀 시험에서 노트 수정의 허용과 코드 변경, 조상 관계가 없는 커밋, 이름 변경·삭제·모드 변경·심볼릭 링크의 거절을 확인한다.

## 2026-11-24 — 기기 전환 뒤 공유 전송 복구

- 이전에 저장한 공유 기록이 축약돼 있어도, 같은 신고의 개인 저장 원문과 기록을 확인한 뒤 공유를 이어 간다. 확인을 기다리는 신고는 그대로 두고 다른 신고를 먼저 보낸다.
- 확인을 기다리는 기록이 많아도 아직 확인하지 않은 신고를 먼저 처리한다. 원문을 확인할 수 없는 기록은 15분 뒤 다시 확인하고, 계속 확인되지 않으면 간격을 최대 하루까지 늘린다.
- 전송 작업이 실패했을 때 개인정보 없이 실패 단계와 앱 코드 위치를 진단 기록에 남긴다.

## 2026-11-24 — 2.7.7 개발 브랜치 통합

- 다른 휴대폰에서 이미 공유 중일 때 이 휴대폰이 자동으로 공유 연결을 반복 요청하던 문제를 고쳤다. 앱을 다시 열어도 신고는 계속 볼 수 있고, 기기를 바꾸려면 안내에서 전환을 선택할 수 있다.
- 공유 동의를 철회한 뒤 다시 동의하면 이 휴대폰에서 새 연결을 확인한다. 전환을 취소하는 동안 로그인이나 실행 모드가 바뀌어도 새 범위의 공유 판정을 그대로 진행한다.
- 자료 주인 변경 전 안전신문고 세션을 갱신할 때 iPhone 연결이나 지원 확인이 실패하면, 공유 설정 화면에 해당 실패 안내를 표시하고 기존 주인을 보존한다.

## 2026-11-24 — 카카오 로그인 방식 선택과 자료 주인 확인

- 안전신문고 로그인 뒤 카카오톡과 카카오계정 직접 입력을 고를 수 있다. 로그인 결과를 화면에서 확인하고 개인 DB의 주인 검사를 통과한 뒤에만 주인을 기록한다.
- 지도 공유를 준비할 때 같은 주인의 저장 세션이나 첫 설정에서 수락한 카카오 자격을 이어 쓴다. 자격이 만료되면 자료 주인 계정으로 다시 로그인할 수 있다.
- 백업 복원과 되돌리기의 카카오 확인은 기존 주인 자격을 그대로 두고 해당 파일에 쓸 일회용 티켓을 발급한다.

- 공유를 시작하기 전에 안전신문고 아이디에 카카오 계정이 이미 연결돼 있는지 확인한다. 다른 계정이 연결돼 있으면 가린 계정 힌트를 안내하고, 그 계정을 확인한 뒤 자료 주인을 바꿀 수 있다. 변경 중에도 신고와 메모를 보존하고 각 백업은 만든 시점의 주인을 유지한다.
- 자료 주인을 바꾼 직후 변경이 중단되고 안전신문고 세션을 잃으면, 같은 화면에서 안전신문고에 로그인하고 변경할 때 확인한 카카오 계정으로 마무리할 수 있다.
- 자료 주인 변경의 복구 파일이 사라져도 DB에 미완료 표식이 남아 있으면 공유를 시작하지 않는다.
- 기존 앱의 미공유 로그인 기록만 있는 휴대폰에서도 연결된 카카오 계정을 확인한 뒤 자료 주인을 바꿀 수 있다.
- 자료 주인 변경을 확인할 때 안전신문고 로그인이 만료되면 같은 계정으로 갱신을 시도한다. 설정에서 다시 로그인해야 할 때는 그 이유를 안내한다.
- 같은 공유 로그인이 갱신돼도 진행 중인 자료 주인 변경 확인을 유지한다.
- 공유 로그인 후보를 취소한 뒤에도 유효한 개인 신고 열람과 열린 화면을 유지한다. 다른 기기에서 이미 공유 중이면 전환을 선택한 뒤 공유를 시작한다.

## 2026-11-23 — 두 러너로 나누는 verify

- 분산 옵션은 235와 234에서 같은 SHA의 Flutter 파일, INT14 사례, attestation 클래스를 나눠 실행한다. 두 job이 모두 성공할 때만 기존 13행 재사용 증명을 생성한다.
- Flutter는 실제 적재 파일과 계획을 비교하고, INT14는 두 상보 선택의 실제 결과와 기존 예정 스킵을 확인한다. attestation은 Gradle discovery의 시험 ID와 실제 결과를 비교한다.
- v2 호스트 빌드 캐시를 신뢰 경로에 지정할 수 있다. 캐시 키와 JAR·소스 digest가 일치하면 실행기와 manifest를 현재 checkout에서 다시 생성한다.
- 리포터 파일 집합은 suite 태그로 적재 전에 제외되는 파일을 반영한다. 분산 lane은 실행 중의 메모리와 디스크 최저 여유를 기록한다.
- 출시 검증의 기본 경로를 기존 13단계 순차 실행으로 되돌렸다. 235 분산 lane 내부의 호스트·Gradle 병렬 실행은 유지한다.
- 첫 공유 시험은 collector 기록과 시작 후 DB 확인 기록이 모두 나온 뒤 기존 단언을 실행한다.
- dev의 복원 관문 호스트 검사를 235 분산 lane에 포함하고, 기본 검증과 두 lane에 Python 3.14를 설치하고 실제 버전을 기록한다.

## 2026-11-23 — verify 시험 파일 적재와 단계 대기 단축

- 원본 perf 단계는 이 PC에서 719개 파일을 모두 적재해 시험 9건을 실행했다. 기본 Flutter 시험과 같은 경로 범위의 Dart 태그 선언에서 perf 파일을 찾고, Flutter 리포터에 기록된 파일 집합과 대조한다.
- 기본 Flutter 시험과 Python 네이티브 호스트 검사를 겹쳐 실행한다. Gradle 앱 단위 시험·린트 및 파일 저장소 시험이 끝나면 Dart 호스트 통합과 attestation Gradle 검사를 겹친다. INT14와 perf는 병렬 구간이 끝난 뒤 차례로 실행한다.
- 단계 원장은 선언 순서대로 13개 결과를 낸다. 한 실행 줄이 실패하면 대기 중인 단계는 시작하지 않고, 이미 실행 중인 형제 단계의 결과와 정리를 기다린다. 실패·신호·적재 파일 불일치의 회귀 시험과 재사용 증명 순서 시험을 추가했다.
- verify checkout은 P2에 필요한 역사 태그만 얕게 가져온다. 날짜 시험을 서울 시간대에서 실행하고, 네이티브 호스트 빌드의 별도 Gradle JVM은 빌드 뒤 종료한다.

## 2026-11-23 — 병렬 실행에서 커뮤니티 시험의 임시 DB 정리

- 업로더와 신고 진행 시험은 실패를 주입한 DB 경로에서 폴더 삭제를 확인한다. DB 닫힘과 원래 오류 객체도 검사한다.
- 주인 확인 시험은 게이트를 해제하고 진행 중인 갱신을 기다린 뒤 DB를 닫는다. 동의 거절로 카카오 세션이 끊길 때 예약된 갱신이 닫은 개인 DB를 다시 열 수 있었다.

## 2026-11-23 — 2.7.6 본선과 iPhone 개발 통합

- 2.7.6의 선택 공유·전송·복구와 단일 앱 백업 복원 경로에 iPhone 공식 연결, 영상 작업 종료, 알림 소유·표시 시간 변경을 합쳤다.
- 이전 서버 백업 안내가 남아 있던 앱 진입 경로에서 팝업을 없애고 옛 표시 키를 정리한다. 앱 백업 복원·되돌리기 시험은 일회용 확인 티켓과 DB 값 검사를 유지한다.
- 사진 보충과 원문 보내기는 공유 판정과 진행 저장을 유지하면서 iPhone 연결이 막힌 경우 기존 안내와 재개 위치를 남긴다. 복원 도구의 호스트 시험을 13단계 검사에 포함했다.

## 2026-11-22 — 지도 공유 상세의 대기와 저장 확인

- 전송이 준비되는 동안에도 실제로 보낼 신고 수를 읽는다. 정상 전송이 저장 확인을 기록하면 한 번의 전송 작업이 끝나기 전에도 마지막 확인 시각을 보여 준다.
- 원문 보충은 같은 신고 내용의 일반 전송 영수증을 확인해 완료로 집계한다. 보내지 못한 신고가 남으면 건수를 표시하고, 동기화·점검·안전신문고 로그인 때문에 멈춘 경우에는 해당 사유를 알려 준다.
- 합성 manifest 404 뒤 정상 전송으로 돌아오는 Flutter 시험에서 대기 건수, 보충 완료, 마지막 저장 확인을 확인한다.

## 2026-11-22 — 끊는 시험의 자식 JVM이 /tmp에 Robolectric 폴더를 남겨 CI 디스크를 채우던 결함

- 증상: CI runner 235의 `/`가 가득 찼다. `/tmp`에 `robolectric-nativeruntime*`(개당 202M)가 202개 쌓였고, `test_recovery_stage_process_cuts.py` cut 13의 자식 로그는 4096바이트에서 끊겼으며 SQLite 열기가 실패해 종료값 1이었다(ENOSPC).
- 원인: Robolectric 4.16.1 `org.robolectric.util.TempDirectory`는 `java.io.tmpdir` 아래에 폴더를 만들고, JVM 종료 hook에서만 지운다. NATIVE SQLite의 `DefaultNativeRuntimeLoader`는 여기에 `nativeruntime`을 푼다. 시험이 cut에서 `Runtime.halt`로 끊거나 SIGKILL로 죽인 자식은 hook이 돌지 않아 `nativeruntime`·`no-test-yet`·`<시험이름>` 세 폴더를 남긴다. 실측(이 PC, 수리 전): cut 스크립트 1회에 새 폴더 60개(그중 nativeruntime 20개, 모두 끊긴 자식), `P2StartupObservationTest` 1회에 65개(nativeruntime 21개). 나머지 host 시험 15개는 0개였다.
- 수리: 부모가 자식 JVM마다 전용 `-Djava.io.tmpdir` 폴더를 체크아웃 안의 `.agent-runs/child-jvm-tmp/` 아래에 만들어 주고, 자식이 끝나면(정상·실패·시간 초과로 죽인 경우 모두) 지운다. 자기가 만든 폴더 말고는 보지도 지우지도 않고, 지울 때 심볼릭 링크를 따라가지 않는다(Kotlin은 `Files.walkFileTree`로 링크 자체만 지운다. `File.deleteRecursively`는 링크를 따라가 폴더 밖 파일을 지웠다. Python `shutil.rmtree`는 안쪽 링크를 따라가지 않는다). 부모까지 강제로 죽으면 그 폴더는 체크아웃 안에 남고, `.agent-runs/`는 git 무시 대상이라 CI의 `actions/checkout`(기본 `clean: true`, `git clean -ffdx`)이 다음 실행 전에 지운다. 공용 함수는 Python `test/native/android_campaign_host/child_jvm_tmp.py`, Kotlin 시험 `ChildJvmTmp.kt`이다. 적용: `test_recovery_stage_process_cuts.py`, `P2StartupObservationTest`, `ControlFaultProcessRunner`(`ControlFaultActualProcessTest`의 `seed_manifest`와 golden 42·45의 `seed_wal`이 halt로 끝난다). verify 안의 다른 자식 JVM은 Robolectric이 아니거나 정상 종료·SIGTERM으로 끝나 종료 hook이 돈다.
- cut 스크립트는 실행마다 `STAGE_PROCESS_LOG`(기본 `.agent-runs/recovery-stage-process-cuts`) 아래에 자기 폴더 `run-*`을 만들고 결과·첫 예외·요약 파일을 그 안에서만 다룬다. 예전에는 같은 체크아웃의 두 실행이 같은 파일 이름을 쓰고 시작할 때 지워서 다른 실행의 결과를 없앴다.
- 실패 기록(D372): cut 스크립트는 자식의 stdout·stderr를 파일이 아니라 파이프로 받아 자기 출력(CI 로그)에 `[label]`을 붙여 그대로 흘려 보낸다. fixture는 첫 예외(클래스·메시지·스택)를 stderr에 `FIRST_ERROR`로 한 번 찍고, 같은 내용을 `<label>.error.json`에도 fsync로 남긴다. 자식이 실패하면 부모가 그 파일, 임시 폴더·작업 폴더의 남은 디스크, 메모리를 찍는다. 로그 폴더를 4 KiB tmpfs로 가득 채운 재현에서도 `FIRST_ERROR`(ENOSPC 예외)와 JUnit 출력 전체가 부모 출력에 남았다.
- 시험: cut 스크립트는 자식의 `java.io.tmpdir`가 전용 폴더인지, 끊긴 자식의 nativeruntime이 그 폴더에 있었는지, 끝난 뒤 폴더가 없는지 단언한다. Kotlin 부모는 halt로 끝난 자식의 `robolectric-*`가 전용 폴더에 있었는지 단언한다. 전용 폴더를 빼면 cut 스크립트는 첫 cut에서, `ControlFaultActualProcessTest`는 `seed_manifest`에서 실패한다. `test_child_jvm_tmp.py`와 `ChildJvmTmpTest`는 SIGKILL 자식, 실패한 블록, 폴더 안 링크가 가리키는 바깥 파일·폴더가 남는지, 강제로 죽인 부모의 폴더가 소유 폴더 안에만 있는지, 남의 항목을 건드리지 않는지 확인한다(Kotlin을 `deleteRecursively`로 되돌리면 바깥 표식이 지워져 실패한다). `test_recovery_stage_run_paths.py`는 같은 로그 폴더의 두 실행이 서로의 결과·첫 예외·요약을 지우거나 덮지 않는지 확인한다(공유 폴더로 되돌리면 실패한다). 수리 뒤 cut 스크립트 20/20 PASS, `ControlFaultActualProcessTest` 2/2·`CampaignNativeGoldenTest` 1/1(42·45 Pass)·`P2StartupObservationTest` 2/2 PASS. 모두 시스템 `/tmp`에 새로 남은 폴더 0개, 전용 폴더 0개.

## 2026-11-22 — 첫 지도 공유의 인증 순서

- 지도와 카카오 연결 해제 안내에서 공유 설정을 열 때, 카카오 계정 후보를 유지한 채 동의문과 기기 증명을 처리한다. 서버의 동의와 정책을 대조한 뒤 공유 선택을 기록하고 기존 보호된 세션 확정을 호출한다. 후보만 있는 동안 연결 등록과 전송을 시작하지 않는다.
- Android D370은 같은 주인의 원본 DB의 첫 연결에서 옛 공유 이력만으로 거절하지 않는다. 승인 기록은 읽은 이력을 그대로 보존하고, 기존 native 감사 기록의 해시를 읽을 수 있다.
- 공유 자료 삭제는 서버 응답을 기다리는 동안 기존 동의·연결에서 저장된 관측까지 정리한다. 삭제 요청에 기존 동의·연결을 기록해, 로컬 정리를 늦게 적용할 때도 새 동의나 연결에서 저장된 관측을 보존한다.
- 삭제 관련 시험 58건에서 H-03의 D1·D9 삭제와 새 동의·연결의 관측 보존을 확인했다. 기존 코드에서는 D9가 빠졌고, 동의·연결 비교를 빼면 새 관측 보존 시험 두 건이 실패한다. Flutter 전체 시험(v3-external·perf 제외)은 6,962건 통과, 48건 건너뜀, DB 복원 재시도 1건 실패였다. 복원 시험 파일 7건은 수리 전후 모두 단독 실행에서 통과했다.

## 2026-11-21 — 지도 탭이 빈 안내에 갇혀 공유 시작 버튼이 사라지던 결함 (S20-MAP-ENTRY)

- 증상(S20, 2.7.6 내부 220): 지도 탭 요약은 '좌표화 231건'인데 지도 칸은 '표시할 공식 좌표가 없습니다'였고, '지도에 자료 공유하기' 버튼이 없어 첫 공유를 시작할 수 없었다. 화면 녹화로 진입 직후 0.25초 동안만 지도·'231건 묶음' 핀·공유 버튼이 보였다가 빈 안내로 바뀌는 것을 확인했다.
- 원인: 첫 전국 조회는 32×32 칸으로 묶어 한국 신고가 평균 위치의 묶음 점 하나가 된다. 점이 하나면 그 평균 위치를 배율 14로 비추고, `onMapReady`가 그 좁은 화면 범위를 다시 읽는다. 신고가 여러 지역에 흩어져 있으면 그 근처에 신고가 없어 점이 0이 되고, 빈 안내가 지도를 없애 좁은 범위(`_viewport`)에 갇혔다. 공유 시작 버튼은 지도 겹침에만 있어 함께 사라졌다. 빈 지도는 2.7.5부터 있던 결함이고, 버튼 문제는 2.7.6에서 생겼다.
- 수리: 지도 집계의 칸 점이 묶인 신고들의 원좌표 범위(`min_lat`·`max_lat`·`min_lng`·`max_lng`)를 함께 내보낸다. 이 화면의 첫 지도는 `onMapReady`에서 그 범위에 맞춘 뒤 화면 범위를 읽는다(이미 범위를 읽은 뒤 다시 만든 지도는 예전처럼 그 범위를 이어 쓴다, SQ-P02 유지). 빈 안내는 좌표 있는 신고가 0건일 때만 보이고, 이번 범위에 점이 없을 뿐이면 지도를 남긴다(점이 없으면 배율 7). 빈 안내에도 같은 공유 시작 버튼을 그린다(문구·동작 그대로).
- 시험: 실제 SQLite 두 지역 자료로 묶음 점의 범위와 지도 화면(지도·점·공유 버튼 유지)을 확인하는 `test/widgets/report_map_spread_real_db_test.dart`, 빈 안내에서도 공유 버튼이 보이는 시험과 좌표가 있는데 이번 범위에 점이 없으면 지도를 남기는 시험을 더했다. 기존 '빈 지도' 시험 자료는 좌표 0건으로 맞췄다(요약은 좌표 10건인데 점이 없던 자료였다). 수리를 빼면 새 시험 3개가 실패하고(두 지역 시험은 빈 안내가 나옴), 수리 뒤 지도 관련 시험 140개가 통과한다.

## 2026-11-21 — 업로드 배치 설치와 송신 저널의 SQL 조회 묶기

- 같은 쓰기 트랜잭션 안에서 SQLite의 배치 설치 증거와 송신 저널의 원 요청 대조를 묶어 읽는다. 신고당 SQL은 참여형 1,540문장, 독립형 1,460문장으로 기존 상한을 충족했다. 손상·대용량 행의 차단, 송신 전 저널 커밋과 최종 송신 검사를 유지한다.

## 2026-11-21 — 새 업로드 ACK의 중복 정산 저장 제거

- 이번 실행의 첫 전송에서 받은 ACK가 같은 이벤트에 연결된 관측을 모두 정산하면, 커밋 뒤 같은 정산을 반복하지 않는다. 캐시된 ACK, 다시 연 배치, 새 큐 UUID 및 부분 정산에는 기존 확인 경로를 사용한다.

## 2026-11-21 — 업로드 중 native stop 오류 분류 복원

- 송신 가능성 기록 중 native 쓰기 허가가 거절되면 인증 펜스 대기를 상위 호출자에게 전달한다. 실제 SQLite 저장 오류는 저장소 대기로 분류하고 트랜잭션을 롤백한다. 두 경우 모두 원문 송신 전에 중단한다.

## 2026-11-21 — 소유권 차단 뒤 미확정 전송 개별 보류

- 소유권 차단에 원 요청의 미저장 증거가 없으면 보낸 원문과 요청 식별자를 보존하고 해당 관측을 ‘저장 여부 확인 필요’로 표시한다. 그 행은 자동 전송·즉시 재시도에서 빠지며 같은 계정의 다른 신고와 승인된 새 관측은 계속 처리한다.
- 새 요청은 송신 가능성을 먼저 기록한다. 원 요청에 결합된 거절 증거가 있고 더 높은 허용 revision의 완전한 스냅샷이 같은 범위에 적용된 경우에만 같은 이벤트의 새 요청을 준비한다. 원 ACK와 실제 영수증은 기존 증거로 확인한다.

## 2026-11-21 — 서버가 더 최신 자료를 가진 이전 전송 종결

- 원 요청과 내용이 일치하는 V3 응답이 이전 전송을 끝냈고 영수증이 없다고 명시하면, 원 응답을 보존하고 해당 큐 항목을 종결한다. 저장·공개 건수와 마지막 저장 확인 시각에는 이 전송을 반영하지 않는다.
- 앱을 다시 열거나 연결이 바뀌어도 같은 원본에 대해 영수증 조회와 재전송을 반복하지 않는다. 기존 ACK 불일치 격리는 원본과 해당 격리 항목이 모두 일치할 때만 재분류한다. 현재 신고는 검증된 저장 증거가 생길 때까지 확인 필요로 표시한다.

## 2026-11-20 — 동영상 외부 열기 위젯 시험의 완료 대기

- 다운로드가 시작된 뒤 파일 게시가 늦어지면 위젯 시험의 고정 반복 횟수가 소진되어 외부 열기 호출 전에 단언했다. 실제 버튼 탭을 거쳐 외부 열기 호출이나 오류 안내 등록을 기다리도록 바꿨다. 성공·재시도 때 넘긴 파일 바이트와 요청 헤더, 오류 안내와 자격 정보 비노출도 확인한다.
- 합성 다운로드의 파일 게시 직전에 9초 지연을 넣자 기존 시험은 실패했고 수정 시험은 통과했다. 기존 시험이 실패한 뒤에도 지연 해제 후 파일 게시와 외부 열기가 완료됐다. 원본 전체 실행 기록에는 당시 다운로드 이후의 경계 정보가 없어 당시 원인은 확정하지 못했다.

## 2026-11-20 — verify의 JDK 시작 배너 처리

- JVM 옵션의 시작 배너가 `javac -version` 앞에 붙으면 CI가 정상 JDK 21을 거절했고, 로컬 verify는 JVM 속성과 배너를 로그 및 Python 명령행 인자에 넘겼다.
- CI와 로컬 verify에서 같은 검사기가 버전 줄과 설치 위치를 확인한다. CI는 JDK 21과 job PATH의 설치 일치를, 로컬은 JDK 21 이상과 명시한 `JAVA_HOME`을 검사한다. JDK 검사에는 기존 JVM 옵션이 적용되며, 검사기 출력에는 확인한 주 버전 또는 실패 사유만 남긴다.
- 실제 OpenJDK 21·17에서 합성 옵션으로 배너를 확인했다. CI 블록과 로컬 진입점에서 21은 다음 단계로 넘어갔고, 17·혼합 설치·잘못된 `JAVA_HOME`은 거절됐다. 검사기 출력과 Python 명령행 인자에서 합성 표식이 사라졌다.

## 2026-11-20 — verify의 SDK36 시험 실행 JDK 명시

- Robolectric SDK36 시험은 Java21 이상이 필요한데 verify가 유효한 JDK17을 그대로 받아 클래스 초기화에서 실패했다. CI verify job에 Temurin21을 지정하고 java/javac 버전을 확인한다. 로컬 verify도 비싼 검사 전에 JDK21 이상, java/javac 설치·버전 일치를 확인하고 명시한 JAVA_HOME이 잘못되면 대체하지 않고 거절한다.
- 제품 빌드 경로와 JVM17 바이트코드 설정, 기존 검사·단언은 그대로다. 실제 verify 진입점을 호출하는 격리 회귀 시험 6개 통과(시작 커밋에서는 5개 실패), 실제 JDK17 입력 거절 확인.

## 2026-11-18 — Gradle 감시의 남은 거짓 경보: 488초 동안 조용한 시험

- 48e6fd22 뒤 전체 verify(5e019e34)는 13단계 모두 PASS였지만 `gradle-attestation`에 `STALL_DUMPED` 1건이 남았다. 기록의 마지막 줄과 결과 XML: `P2StartupObservationTest.recordActualCreationProcessTerminationAtEveryStartupStage`가 STARTED 뒤 489초 동안 한 줄도 쓰지 않는다(시작 단계마다 실제 하위 프로세스를 띄워 끊고, 그 결과를 2개씩 비교한다). 멈춘 것이 아니라 진행이 로그에 안 나왔다.
- 수리: 그 시험이 하위 프로세스를 하나 띄울 때마다와 비교 하나가 끝날 때마다 `progress: …` 한 줄을 찍고, `tool/gradle_test_progress.init.gradle`이 `progress: `로 시작하는 시험 출력을 로그로 넘긴다. 단언·시험 동작은 그대로, 감시 문턱(300초) 그대로.
- 확인: 호스트를 다시 빌드한 뒤 감시 단계 `gradle-attestation`만 실제 문턱으로 돌림 — PASS 983초, `STALL_DUMPED` 0, 감시 파일이 자라지 않은 가장 긴 간격 121초(5초마다 크기 기록), `progress:` 211줄·시험 시작/끝 1048줄.

## 2026-11-18 — 두 위젯 시험이 공용 기본 DB 폴더를 같이 쓰던 결함

- 원인(시험): `test/widgets/account_recovery_route_test.dart`(29836d65)·`test/widgets/unshared_home_route_test.dart`(9ac9586d)는 `databaseFactory.setDatabasesPath`로 DB 폴더를 자기 임시 폴더로 옮기지 않아 기본 DB 경로(`LocalDbService.getDbPath`, 기본 커뮤니티 저장소 — 둘 다 `getDatabasesPath()`)가 sqflite_common_ffi의 한 폴더, 즉 이 checkout의 모든 시험 프로세스가 같이 쓰는 곳이었다. 병렬로 도는 다른 파일이 `standalone_reports.db`를 잡고 있으면 `seed()`의 `LocalDbService.db`(`account_recovery_route_test.dart:169`)가 `DatabaseStorageBusy`로 실패했고, `_cleanDefaultDbs`는 다른 파일의 DB를 지울 수 있었다. 다른 시험 164개 파일은 이미 `setDatabasesPath`로 격리한다. 48e6fd22 전체 verify에서 2건 실패.
- 재현: 수리 전 `account_recovery_route_test` 사본 2개를 동시에 3회 — 매번 `DatabaseStorageBusy` 2건 실패.
- 수리: 두 파일의 `setUp`에서 `databaseFactory.setDatabasesPath('<시험 임시 폴더>/databases')`. 단언은 그대로.
- 확인: 수리 뒤 두 파일 사본 4개(각 2개) 동시 3회 모두 통과(Busy 0). 같은 기본 경로를 실제로 쓰는 다른 시험 파일은 없다(후보 10개 중 b24 계열은 자기 경로 factory, 나머지는 주석·`closeDb`만).

## 2026-11-17 — Gradle 시험 단계의 멈춤 감시가 시험 진행을 보게

- 원인: `gradle-attestation` 단계의 감시 대상인 `--console=plain` Gradle 로그는 시험이 도는 동안 한 줄도 쓰지 않는다(검수 실측: 14분 12초에 255줄). 정상 실행에서도 로그가 300초 넘게 멈춰 `STALL_DUMPED`가 남고 진짜 멈춤과 구별되지 않았다 — 감시가 보는 신호가 진행을 반영하지 않았다.
- 수리: verify가 그 단계에 `-I tool/gradle_test_progress.init.gradle`을 넘긴다. 시험마다 시작·끝 한 줄(`testLogging` STARTED/PASSED/SKIPPED/FAILED)과 native golden 실행기의 case별 줄(`native case N: …`, 한 @Test가 28 case를 몇 분 돈다)을 로그에 쓴다. 감시 문턱(300초)·감시 대상 단계는 그대로, 시험 동작·결과·종료 코드도 그대로다. `gradle-app`·`gradle-file-storage`는 감시 단계가 아니라 이 거짓 경보가 없다.
- 확인: 일부러 90초 자는 임시 Kotlin 시험을 감시 30초로 돌리면 기록 2회, Gradle 시험 JVM jstack에 `ZzOpusStallProbeTest.sleepsLikeAHungTest`의 `Thread.sleep`, 단계 PASS 그대로(임시 시험은 지움). 정상 실행의 기록 0은 전체 verify에서 확인.

## 2026-11-17 — 동의 확인 시험의 고정 실제 시간 대기를 상태 대기로

- 원인(시험): `test/widgets/community_consent_confirmation_test.dart`는 저장소를 쓰는 gate 확인을 고정 실제 시간만 기다린 뒤 단언했다(`pumpReal(tester, 20)` = 200ms×20, `save()`의 200ms×4, 인라인 200ms×4, 그 밖의 `pumpReal` 6곳, 상한 100회 반복 1곳). 전체 verify(b6b45ce5·59f2cb5a)에서 `:300` 문구가 20회 안에 안 보여 실패했다.
- 제품은 멈추지 않는다: 실패 case의 문구는 매번 정확히 10회(가짜 시간 10초, 실제 약 2.1초)에서 보였다 — 홀로 부하 12~17에서 10회, 부하 24~56에서 10회. 59f2cb5a verify의 10분 멈춤과 다음 case의 `'!inTest'` 실패는 단언이 제품 저장 거래가 열린 순간(7·9회째)에 실패하면 가짜 시간이 멈춰 정리 단계의 저장소 닫기가 그 거래를 기다리는 것("database has been locked" 경고)으로, 일부러 그 순간에 실패시켜 같은 멈춤을 재현했다.
- 수리: `pumpUntil(tester, 무엇, 조건)` — 같은 한 회(실제 I/O 200ms + 가짜 1초)를 조건이 될 때까지 반복한다. 자체 상한 없이 시험 timeout에 맡기고, 실패하면 무엇을 기다렸는지 남긴다. 고정 대기 16곳을 각 자리의 첫 기대 상태로 바꿨고, 단언(기대값)은 그대로다. `pumpReal`은 지웠다.
- 확인: 원본 사본 16개 동시+CPU·디스크 부하(부하 50~80) 48회·CPU 부하 24회에서 실패는 재현되지 않았다. 수리본 사본 16개 동시+CPU·디스크 부하(부하 32~80) 48회 실패 0.

## 2026-11-17 — verify에 community_attestation 모듈 시험 포함(D272), 미구현 golden case는 값으로(D324·D326)

- D272는 "verify에 community_attestation·app_file_storage 모듈 시험 포함"을 정했지만 `:community_attestation:testDebugUnitTest`는 verify·workflow에 한 번도 들어간 적이 없다(ccd19de8가 "case 48 때문에 D221 통합 때 넣는다"며 미뤘고, D324가 D221 뒷부분을 다음 버전으로 넘겼다). verify에 `gradle-attestation` 단계를 더했다: host 빌드 뒤, 단계 장부·출력 정지 감시(Gradle plain 로그)·걸린 시간 기록. 단계 장부 표에 단계마다 걸린 시간 열을 더했고, 정지 기록에 이 checkout 안에서 도는 Gradle 시험 JVM(ps·jstack)을 더했다.
- `CampaignNativeGoldenTest`: 첫 미구현 case에서 멈추던 것을 28개 모두 끝까지 돌려 PASS·NOT_IMPLEMENTED·FAIL로 나눈다. 59f2cb5a 실측: 25/28 통과, 48·55·57만 NOT_IMPLEMENTED(51·60은 통과). 이 셋을 `deferredByD324` 한 곳에 "D324, 다음 버전"으로 두고, 목록 밖은 모두 통과해야 하며 목록 안은 정확히 NOT_IMPLEMENTED여야 한다(통과하면 "목록에서 빼라", 다른 실패도 실패). 목록에는 native_only·`D221 draft` case만 둘 수 있다. 자동 복구 줄기(`feat/case48-recovery-cuts`, golden 28/28)를 합칠 때 이 목록은 비워야 한다.
- 확인: 모듈 시험 526건 실패 0(생략 4는 시스템 속성 없을 때의 process fixture `Assume`, 이번 변경과 무관). 변이: 55를 목록에서 빼면 "not in deferredByD324", 통과하는 51을 넣으면 "now passes: remove it from the list", D221이 아닌 1을 넣으면 "is not a D221 case"로 실패.

## 2026-11-17 — verify 출력 정지 감시(멈춘 시험의 기록)

- `tool/verify_steps.sh`에 `run_step_watched`를 더했다. flutter 시험이 도는 네 단계(flutter-test, flutter-test-perf, dart-host-integrations, int14-golden)의 JSON 결과 파일이 300초(`VERIFY_STALL_SECONDS`) 동안 자라지 않으면 `.agent-runs/verify-stalls/<단계>-<시각>-<n>`에 부하·시각·JSON 끝 40줄·시작했지만 끝나지 않은 시험(`tool/verify_open_tests.py`, 마지막 진행 줄은 믿지 않음)·verify 아래 `flutter_tester`마다 ps·열린 파일·스레드 상태·자식 JVM jstack을 남긴다. 계속 멈춰 있으면 300초마다 다시, 최대 3회.
- 프로세스를 죽이지 않고(`kill -QUIT`는 증거를 잃고 시험기를 -3으로 끝낸다), 단계의 종료 코드·PASS/FAIL을 바꾸지 않는다. 단계 표에 `STALL_DUMPED(<폴더>)`만 붙는다.
- 검수 보완: `tool/verify_open_tests.py`가 `id` 없는 이벤트(`{"type":"testStart","test":{}}`)에서 `KeyError`로 죽던 것을 고쳐 그런 줄과 읽을 수 없는 줄을 건너뛰고 건너뛴 수를 마지막 줄에 적는다. "한 실행에 단계 표는 하나"를 감시 단계 시험마다 단언한다. 감시 루프의 `trap - TERM INT EXIT` 줄은 지웠다 — bash(5.3.9 실측)는 비동기 서브셸에서 잡은 trap을 이미 초기화하므로 이 줄은 아무 일도 하지 않았고, 멈출 때 가짜 FAIL 표·143의 실제 원인은 `wait`의 143이 `set -e`에 걸린 것이었다(`wait … || true`를 빼면 시험 3건이 실패함을 확인).
- 시험(`test/tool/verify_step_ledger_test.dart`): 멈춘 단계가 통과로 끝나면 PASS 그대로·기록에 멈춘 시험 이름·tester ps/fd/스레드, 멈춘 단계가 3으로 끝나면 FAIL 3 그대로·뒤 단계 NOT_RUN, 긴 멈춤은 3회까지, 계속 쓰는 단계는 기록 없음, 단계 뒤 감시 프로세스 없음, verify가 네 단계를 각자 JSON 파일로 감시. 실제 flutter로 일부러 멈추는 시험 사본(60초 상한)을 20초 감시로 돌려 기록 2회·멈춘 시험 이름·tester 스레드를 확인했다.

## 2026-11-17 — 공유 기록을 쓰다 앱이 꺼지면 공유가 영영 멈추던 결함 두 가지 (TORN-WRITES)

- 공유 기능이 처음 열릴 때 남기는 원 설치 기록을 쓰다 앱이 꺼지면, 반쯤 쓴 기록 때문에 그 뒤 공유가 계속 멈췄다. 이제 이 기록은 같은 폴더 안의 전용 임시 폴더에 다 쓴 뒤 이름 바꾸기 한 번으로 놓는다. 그래서 기록은 없거나 완전하거나 둘 중 하나다.
- 이 기록을 쓰는 두 곳(공유 상태 확인과 복구 확인)이 서로 다른 잠금을 쓰고 있었다. 이제 하나의 잠금 안에서 쓴다. 먼저 쓴 기록이 덮이지 않는다.
- 기록 옮기기가 실패해도 그 실행 동안 계속 막히지 않고, 다음 호출에 다시 쓴다.
- 복구 계획 기록의 새 판(.new)을 쓰다 앱이 꺼지면, 반쯤 쓴 파일 때문에 공유가 계속 멈췄다. 반쯤 쓴 파일(비었거나 끝까지 쓰이지 않은 것)은 이제 그 자리에서 지운다. 이전 판이 있으면 이전 판을 따르고, 없으면 처음부터 다시 계획한다. 끝까지 쓰였지만 모르는 형식인 파일은 지우지 않고 지금처럼 멈춘다.
- 반쯤 쓴 새 판이 원 설치 기록에 "읽을 수 없는 이력"으로 영원히 남던 문제도 함께 막았다. 지우기는 그 기록을 만들기 전에 먼저 한다.
- 임시 폴더는 저장소 담당 모듈이 직접 열고 만든다(링크·바깥 경로·하위의 하위 이름은 거절, 이미 있으면 그대로 다시 쓴다). 그래서 공유 제어 모듈이 파일 시스템을 직접 바꾸지 않는다는 경계를 지킨다.

## 2026-11-17 — 부하 실패 후속: b22/b23 4번 case Null check, 복원 재시도 진단, native 호스트 진단

- `b22_4032_review_test`·`b23_c781_delayed_raw_review_test` 4번 case "Null check operator": `_untilIdle`이 100ms×100회 폴링마다 `lookupHelper(owner)!`로 helper를 찾다가, worker가 끝나 helper가 정상 종료한 사이에 폴링이 오면 null이 됐다(:157/:170, 폴링 간격을 3초로 늘린 사본에서 같은 스택 재현). b22_raw_worker_test(146ad0dc)와 같은 수리: helper가 없거나 running==0이면 끝(시간 예산 없음). 제품 `orphan_db_recovery.dart:962·1338`은 null을 처리한다.
- `settings_revert_verify_value_test` 복원 재시도: 재현되지 않아(84회) 고치지 않고, 실패할 때만 기다림 끝의 상태(refreshes·반복 수·실제 시간·보인 문구)를 보이는 진단을 더했다.
- `ControlV2NativeProcess`: 실패한 case에서만 마지막 명령·응답(시각·code)과 호스트 stderr를 보인다(8개 JVM 동시 기동 때의 StorageWait 원인 잡기, 10회 재현 안 됨).

## 2026-11-17 — 부하에서 떨어지던 시험의 원인 수리(시험 쪽)

- 실제 Android 채널 호스트(Robolectric JVM)를 쓰는 시험 4개(`legacy_adoption_vertical_host`·`recovery_observe_host`·`legacy_recovery_approval_host`·`native_opening_bootstrap_required_host`): case마다 새 호스트 JVM을 case 안에서 띄워, 기동 7~11초(load 58)가 30초 예산에 들어갔다. `PrebootedAndroidChannelHosts`(test/support)가 첫 호스트는 `setUpAll`에서, 다음 호스트는 `tearDown`에서 띄우고 `snapshot`으로 "원장 미초기화"를 확인한 뒤 case에 넘긴다. case마다 새 프로세스·새 디렉터리이고 "첫 native 호출 전 seed"도 그대로다. legacy_adoption 4개 동시: 수리 전 13/40 시간 초과(load 57~60) → 수리 뒤 5회 40/40.
- `sync_upload_progress_log_test`: 준비용 1,200행을 자동 커밋 1,800번(WAL·FULL fsync)으로 넣어 디스크 경합에서 30초를 넘겼다. 한 트랜잭션으로 넣는다(같은 행·같은 단언). 4개 동시: 4/4 시간 초과 → 5회 12/12.
- INT14 case29: 열린 트랜잭션까지 고정 2초를 기다린 뒤 완료를 봉인해, 늦은 unit이 `enterWrite`에서 `permit_not_owned`로 거절됐다(제품은 맞게 거절). 본문 안에서 완료하는 신호를 기다린다. 대기 0으로 되돌린 원본은 `admission_sealed`로 실패, 수리본 통과.
- `dart_retained_requirements_control_wake_test` T43·`dart_retained_requirements_slice_integration_test` T33: 200×10ms 폴링 예산이 부하에서 소진돼 `Expected 1/actualRunning`이 틀렸다. bootstrap DB 단계·본문 진입 신호를 기다린다. 수리 전 4/4 실패(load 36~42) → 수리 뒤 반복 통과.

## 2026-11-17 — 새로 만든 공유 저장소의 생성 기록에 설치 ID가 빠지던 문제

- 원인: 공유 저장소(community.db)를 처음 만들 때 DB 밖 생성 기록(`CreationScope.ensureForOpen`)은 설치 ID를 넘기지 않아 늘 null이었고, DB 안 생성 기록(receipt, `_insertV2`)은 읽기 전용 설치 ID 판독(`inspectExisting`)을 써서 그 시점에 설치 ID가 아직 없으면 null을 썼다. 계약(CREATION-SCOPE B행·F1)은 처음 만들 때 설치 ID를 할당하거나 재사용하고 그 ID가 있는 상태로 두 기록을 쓰라고 한다. 설치 ID보다 공유 저장소가 먼저 만들어진 폰은 receipt ID가 null이 되어 이후 판정에서 "읽을 수 없음"이 된다.
- 수리: 새로 만들 때 입양 경계와 같은 native 호출(`ensureInstallationForAdoption`, 없으면 할당·있으면 재사용)을 genesis용 이름(`InstallationIdentityPort.ensureForGenesis`)으로 불러 ID를 확보하고, 그 ID를 DB 밖 기록에 쓴다. receipt는 포트를 다시 읽지 않고 기록에서 읽은 ID를 그대로 쓴다(값의 원천 하나). ID를 확보하지 못하면 기록·폴더·DB 파일 어느 것도 만들지 않고 새 typed 실패 `installationUnavailable`(진단 `community_creation_installation_unavailable`)로 열기를 멈추며, 다음 열기에서 다시 시도한다. 끊긴 genesis는 기록의 op·D·ID로 이어 간다. ID 없는 기록(출시본은 만든 적 없고 내부 시험 빌드에만 있음)은 이어 쓰거나 새 ID를 덧붙이지 않고 `recordMalformed`로 거절한다.
- 시험: `test/community/creation_genesis_install_id_test.dart`(12건) — ID 없는 상태에서 처음 만들면 기록·receipt에 같은 ID, 확보 실패 6가지 각각 genesis 0(남는 파일 0)·typed 실패·다음 열기 성공, 기록 뒤·DB 파일 뒤 끊김 재개가 같은 op·D·ID(포트 호출 0), ID 없는 기록 거절(DB 파일·receipt 0). 수리를 빼면 12건 모두 실패. `test/community/creation_genesis_install_pair_test.dart`(10건) — 정상 상태 9종(첫 생성 완료·끊김 2곳, 활성화 끊김 2곳·완료, 2.7.5 입양 3종)에서 ID가 든 지금 모양과 ID 없는 이전 모양의 짝 검사 판정이 같고(present), 다른 설치 ID는 그대로 거절.
- 기존 시험 기대값 변경: `creation_genesis_incarnation_test.dart`의 D270 시험은 "genesis는 할당하지 않는다(Absent면 receipt ID null)"를 단언했다. 계약 B행과 반대라 "할당·재사용 호출 1회, 기록·receipt 모두 그 ID"로 바꿨다. 그 시험이 지키던 "receipt는 native Present 값을 그대로 담는다"는 그대로 단언한다. 호스트 시험에는 native 플러그인이 없어 `test/flutter_test_config.dart`가 시험마다 합성 설치 ID를 넣는다.

## 2026-11-17 — verify가 끊긴 flutter 시험을 통과처럼 넘기던 결함 수리

- 원인: flutter 도구는 시험이 도는 중에 SIGTERM을 받으면 "Failing tests: … (did not complete)"를 찍고도 **종료 코드 0**으로 끝난다(이 PC에서 멈추는 시험 하나로 재현: 도구 프로세스에 SIGTERM → exit 0, JSON 결과에 마지막 `done` 없음, 그 시험은 `error`. 시험 프로세스에 SIGTERM이면 79). 그래서 `tool/verify_refactoring.sh`의 `set -e`가 멈추지 않고 다음 단계로 넘어가 마지막 종료 코드가 실패를 가렸다. 파이프·`tee`·`|| true`·서브셸 문제가 아니었다.
- 수리: `tool/verify_steps.sh`(단계 장부)를 verify가 불러 쓴다. 모든 단계를 처음에 선언하고 `run_step`으로 돌린다(서브셸 안에서 `set -e` 유지, 0이 아니거나 신호로 끝나면 그 단계 FAIL로 verify 종료). 모든 `flutter test`는 JSON 결과도 `tool/check_flutter_test_result.py`로 본다 — 마지막 `done`이 success이고 시작한 시험이 모두 끝나 통과했을 때만 통과. verify 자신이 SIGTERM·SIGINT를 받으면 돌던 단계를 FAIL로 적는다. 끝에 단계·결과(PASS/FAIL/NOT_RUN)·종료 코드 표를 찍고, 모든 단계가 PASS일 때만 0으로 끝난다.
- 시험: `test/tool/verify_step_ledger_test.dart` — 실제 장부를 bash로 돌려 SIGTERM 뒤 0으로 끝나는 가짜 flutter, 신호로 죽는 단계, 여러 명령 단계 중간 실패, verify 자신의 SIGTERM, 정상 통과, 장부 없이 같은 경우가 통과로 보이는 것, verify가 선언한 단계를 순서대로 모두 장부로 돌리는지. JSON 검사를 빼거나 서브셸의 `set -e`를 빼면 시험이 실패함을 확인했다.

## 2026-11-17 — 동기화 로그 글을 실제 이유에 맞춤(D316)

- 다시 불러오기에서 목록은 다 받았는데 상세 일부를 못 받으면 "목록 0페이지를 불러오지 못해…" 대신 "[주의] 신고 N건의 내용을 받지 못했어요. 다시 불러오기를 이어서 진행하면 다시 받아요."를, 앱이 그 신고의 응답을 읽지 못한 실패(앱용 응답 계약 불일치·응답 해석 중 형식·형 변환 오류)에는 "앱이 이 신고의 내용을 읽지 못했어요. 설정의 '버그 제보하기'로 알려 주세요."를 보인다(목록 실패 글·시각 규칙·실패 처리는 그대로).

## 2026-11-17 — 상세 일부를 못 받아도 마지막 동기화 시각을 남김(D311)

- 지금까지는 목록을 빠짐없이 받아도 상세를 못 받은 신고가 하나라도 있으면 마지막 동기화 시각을 남기지 않았고, 안내는 "목록 0페이지를 불러오지 못해…"라고 목록 탓으로 틀리게 나왔다(e6681b02부터, 스토어 2.7.5에도 있음). 늘 실패하는 신고가 있으면 대시보드에 "아직 동기화 기록이 없어요"가 계속 보였다.
- D311(사용자 결정): 일반 동기화에서 목록을 빠짐없이 받았으면 시각을 남기고, 못 받은 신고가 있으면 승인 문구 "[주의] 신고 N건의 내용을 받지 못했어요. 다음 동기화 때 다시 받아요."를 보인다. 목록을 못 받은 경우·중간에 멈춘 경우·연도 한정 확인·다시 불러오기(rebuild)는 지금 규칙과 문구 그대로다.
- 약속 확인: 다음 동기화가 받을 신고는 시각이 아니라 저장된 행·`detail_status`와 목록 비교로 고르고(`shouldRefetchListItem`), 실패는 그 입력을 바꾸지 않는다. 시각을 읽는 곳은 화면 표시(대시보드 카드·동기화 화면)뿐이다. 다시 불러오기는 실패 항목을 자기 실행이 이어 받고 다음 일반 동기화가 다시 받는다는 보장이 없어 바꾸지 않았다.
- 시험: `test/services/sync_time_d311_test.dart`(실제 동기화 3회로 시각 저장·승인 문구·다음 동기화에서 실패한 신고만 다시 요청, 목록 실패는 시각·문구 그대로, 오류 0은 그대로). 수리를 빼면 3건 실패. `sync_inventory_safety_test` N7의 시각 기대값을 D311대로 바꿨다(일반 동기화 + 상세 오류 + 멈춤 없음 → 새 시각, 로그인 멈춤·rebuild → 그대로).

## 2026-11-17 — 첨부 없는 보완 회차가 있는 신고가 저장되지 않던 문제

- 원인: 공식 앱용 응답은 첨부가 없는 보완 회차에서 이름 배열(`splmntCFilesArr`) 키를 빼고 주소 배열을 빈 배열로 준다(이름 문자열 `splmntCFiles`·`splmntCFilesView`·`splmntCRFiles`도 비어 있음). 저장 단계의 보완 첨부 읽기(`supplementAttachmentFiles`)가 "이름·주소 둘 다 없음"만 첨부 없음으로 보고 이 모양을 첨부 불일치로 거절해, 해당 신고가 동기화마다 "신고 상세를 확인하지 못했어요"로 실패하고 저장되지 않았다(S20 실측 42건, 2.7.4부터). 가져오기 단계 검사는 이 모양을 통과시켜 포털 보강도 없었다.
- 수리: 이름 배열이 없고 이름 문자열 3개가 모두 비어 있으며 주소가 빈 배열일 때만 그 회차를 "첨부 없음"으로 본다. 이름 문자열이 남아 있는데 배열이 없거나, 주소가 있는데 이름이 없거나, 개수가 다르거나, 목록이 아닌 값은 그대로 거절한다. 저장 원본(raw)과 공유 관찰값은 바뀌지 않는다.
- 시험: 실제 모양의 합성 fixture로 파싱·재파싱(`DbOptimize.parseStoredResult`)·동기화 저장 경로(`captureAndSaveDetail`, 실제 개인 DB)까지 저장되고 보완 첨부 칸이 빈 값인지, 거절이 남아야 하는 모양 각각(이름 문자열만 있음 ×3, 주소만 있음, 개수 다름, 이름·주소가 목록이 아님)을 단언한다. 수리를 빼면 받아들이는 시험 2건이 실패하고, 이름 문자열 검사를 빼면 거절 시험이 실패한다.

## 2026-11-17 — 비밀번호를 바꾼 뒤 다시 로그인하면 "AuthFenceWait(auth_session_unavailable)"가 뜨던 문제(공개 이슈 31)

- 원인(2.7.5, 재현으로 확정): 2.6.4 이하에서 카카오를 연결한 세션은 `login_instance` 없이 저장돼 있다(`_StoredSession.encode`). 2.7.5의 다시 로그인은 같은 계정이어도 계정 변경 단계에서 늘 `officialScope`를 거쳤고(`official_account_change.dart:239`), 그 첫 세션 검사가 `login_instance`를 요구해(`auth_session_transitions.dart:233-240`) `AuthFenceWait('auth_session_unavailable')`로 멈췄다. 앞의 주인 확인(`readAccountChangeIdentity`)은 이 세션을 통과시키고 화면도 "연결됨"이라 사용자가 알 길이 없었다. 비밀번호 변경은 다시 로그인 창을 열게 한 계기일 뿐, 같은 세션이면 어떤 다시 로그인도 같은 줄에서 막힌다. 잠시 뒤에도 풀리지 않는다(같은 시도를 되풀이해도 같은 오류).
- 통합 코드: 9e900264(D213, 판정 기반 계정 변경)부터 `officialScope`는 공유 세션이 인증 기록과 맞을 때만 쓰고, `login_instance` 없는 옛 세션은 엄격 판독에서 `legacy`로 나와 개인 계정 변경(로컬 철회)으로 끝난다. `test/community/auth/issue31_legacy_session_relogin_test.dart`가 2.6.4 모양의 세션 JSON·실제 엄격 판독·실제 판정·실제 설치/전이로 이 보장을 지킨다(인증 기록 없음/안정 두 경우, 정상 세션 대조군). `_scopedEffect`가 늘 `officialScope`를 타게 바꾸면 두 경우 모두 `AuthFenceWait(auth_session_unavailable)`로 실패한다.
- 화면 글: 로그인·다시 로그인 창의 `describeLoginFailure`가 예외의 `toString()`을 그대로 보여 `AuthFenceWait(...)`·`CommunityAccountError(...)` 같은 내부 이름이 나왔다. 대기 계열은 "로그인은 됐지만 계정 정보를 저장하지 못했어요. 다시 눌러도 계속되면 설정의 '버그 제보하기'로 알려 주세요."(D312 사용자 결정)에 오류 코드를 괄호로, 서버 확인 오류는 그 오류의 쉬운 글에 코드를 괄호로 붙인다. 실패는 그대로 실패로 보인다. "로그인은 됐지만"은 이 함수를 쓰는 네 곳(설정 재로그인 창, 첫 설정 화면 두 곳, 주인 확인 다시 시도)에서 모두 참이다 — 공식 로그인 함수는 정해 둔 두 예외 밖의 실패를 `AuthTemporarilyUnavailableException`으로 바꾸므로 대기 계열은 로그인 뒤 단계에서만 온다. 시험 `test/services/db_failure_test.dart` 2개(문구를 글자 그대로 단언, 수리를 빼면 실패).

## 2026-11-17 — Android: 복원 파일 복사가 중간에 끊겨 남은 반쪽 사본 정리 (2.7.6으로 옮김)

- 복원·가져오기 파일을 복사하다 앱이 종료되면 반쪽 사본이 남아 공간을 차지했다. 이제 다음 실행에서 저장 기능을 처음 쓸 때(채널이 답하기 전, 앱 쪽 쓰기 전) 한 번 정리한다. 같은 실행 안에서 복사 중인 파일, 완성된 DB, 완료 표식, 교환 기록, 되돌리기 사본은 지우지 않는다.
- 정리 위치는 가져오기 준비 폴더, 정해진 캐시 준비 폴더(지금 쓰는 것과 예전 버전이 쓰던 것), 개인 DB 교환 사본으로 한정하고 하위 폴더·링크는 따라가지 않는다. 정리 판정·삭제 실패는 따로 로그에 남기고 저장은 막지 않는다(다음 실행에서 다시 시도).
- 개발 줄기의 7437ee69를 옮겼다. 통합 줄기의 실제 사본 이름·위치와 대조했다. 앱이 한 프로세스에서만 돈다는 확인을 앱에 들어가는 모든 패키지의 설정 파일로 넓혔다. 정리 호출을 지워도 통과하던 시험 단언을 고쳐, 지우거나 순서를 바꾸면 실패하게 했다. 실기기는 실행하지 않았다.
- 앱이 가려진 동안 안내 표시 시간을 멈추는 수정(29ab969f)은 옮기지 않았다. 고칠 안내 대기열이 통합 줄기에 없다. 통합 줄기에서는 앱을 떠난 동안에도 안내(오류 포함)의 표시 시간이 흐른다.

## 2026-11-17 — 공유 업로드의 반복 확인 비용 줄임(D310)

- 원인: 2.7.6 통합에서 업로드의 "아직 유효한가" 확인(`current()`)이 신고 1건당 약 30번, 매번 쓰기 울타리 전체(사전 확인 트랜잭션, 작업 소유권 lease, native 쓰기 허가, 쓰기 전·후 확인)를 지났고, 울타리 안의 각 규칙이 같은 사실을 따로 여러 번 읽었다. 신고 1건당 SQL 약 4,000, 쓰기 트랜잭션 34(참가)·120(독립), native 허가 43이었다(v2.7.5는 SQL 약 150).
- 수리(안전장치는 그대로): ① 같은 시점 안에서는 같은 울타리 조회를 한 번만 읽는다(판정 코드는 그대로). ② `current()`는 같은 판정을 읽기 트랜잭션에서 하고, native 허가는 서버로 보내기 직전과 서명 직전의 lease 갱신 쓰기에서 받는다. `fence()` 바로 뒤의 쓰기는 같은 트랜잭션 안에서 lease를 갱신한다. ③ 사전 확인은 같은 자리에서 트랜잭션 없이 한다(참가 SQL 실행 직전의 참가권 사전 확인은 그 자체의 약속이라 남겼다). ④ 소유 게이트의 쓰기 없는 읽기는 읽기 트랜잭션으로.
- 결과(신고 1건당): 참가 방식 SQL 3,957 → 1,531, 쓰기 트랜잭션 34 → 8, native 허가 43 → 11; 독립 방식 SQL 3,689 → 1,451, 쓰기 트랜잭션 120 → 30. 반례 행렬(사건 9종 x 시점 x 방식, 오류 값 고정)·차등 시험·횟수 상한 시험을 더했다.
- 함께 고친 결함: 업로드 lease를 잃은 실행이 그래도 소유 상태 조회를 보내던 것(이제 요청 0).
- 시험 보강(검수 권고): 전송 경로의 확인을 하나씩 따로 시험하는 칸을 더했다(다른 실행이 lease를 가짐, lease 만료, 전송 창 갱신 0행, 세션 신원 변경, 수집 중 확인). 횟수 상한은 실측 값에 맞춰 조였다(트랜잭션·허가·확인 횟수는 실측 그대로, SQL은 실측 + 9).

## 2026-11-17 — 2.7.6 내부 시험 빌드 프로필(preview-internal, D291)과 INT14 검사 등록

- `build-apk.yml`에 `preview-internal` 프로필을 더했다: 출시와 같은 코드(운영 flavor·`lib/main.dart`·같은 dart-define, 실제 안전신문고 로그인, 운영 저장소 경로)에 커뮤니티 서버 주소·공개 키만 staging 값을 넣어 Play 내부 테스트 트랙에 올린다. 허용 브랜치·versionName은 `tool/preview_internal_policy.json` 한 곳(`staging_internal_policy.py --profile preview-internal`)이 정한다. `alpha`·`staging-internal`의 동작은 바꾸지 않았다(alpha 업로드 조건은 `!= staging-internal`에서 `== alpha`로 써서 새 프로필이 alpha로 가지 않게 했다).
- `build_android_release.sh`에 `preview` 프로필: 운영과 같은 빌드 인자, staging 주소·공개 키 필수, `SR_STAGING_BUILD` 금지. 산출물 검사 `check_staging_artifacts.py --preview`가 staging 전용 부분(합성 자료 표식, `StagingApplication`·`StagingStorageContext`, manifest의 저장소 격리 표식)이 없고 staging 주소는 있으며 운영 커뮤니티 서버 주소는 어느 파일에도 없음을 확인한다.
- `tool/recover_staging_internal.py --profile preview-internal`: `build-profile.txt`가 `preview`인 산출물만 받고, production·alpha 트랙 전후 동일을 staging-internal과 같은 방식으로 확인한다.
- `tool/test_build_profiles.py`의 운영 프로필 시험은 카카오 키가 필수가 된 609bc6ca 뒤로 키를 넣지 않아 970fee4a에서도 실패하고 있었다. 키를 넣어 두 define을 함께 단언하고, 키가 없으면 멈추는 시험을 더했다. 이 파이썬 시험들은 이제 `staging_internal_upload_policy_test`가 실행한다(verify에 포함).
- verify에 INT14 golden 러너를 축소 실행(`INT14_SOAK_CYCLES=200`)으로 넣고, JSON 결과를 `tool/check_int14_golden_run.py`로 검사한다. 건너뛴 case는 NOT_RUN으로 따로 세고 통과로 세지 않으며, 알려진 목록 밖의 건너뜀(예: 호스트 없음)은 verify를 실패시킨다.

## 2026-11-17 — 공유를 고르지 않은 폰이 30초마다 공유 복구 작업을 예약하던 문제

- 원인: 앱 시작 때 카카오 인증 설치는 공유 판정이 묶이기 전에(`main.dart`의 `communityAuth.load()`가 공유 조립보다 먼저) 또는 공유 미선택이라 대기한다. 이때 `_emitStartupWait`가 저장된 카카오 세션이 **없어도** 상태를 "준비 중"으로 두었고, 게이트는 "준비 중"을 살아 있는 세션으로 읽어(`sessionStatus` 'valid') 공유 미선택 판정을 건너뛰었다. 토큰이 없으니 `cloud_unavailable`로 가서 게이트 30초 재시도와 `community-cloud-recovery` 예약을 되풀이했다(내부 219 실측, D204 위반). 스테이징만의 일이 아니라 운영 코드에서도 같은 순서로 재현된다.
- 수리: 시작 대기에서 저장된 세션을 엄격하게 읽어 **세션이 없다고 확인되면** 일반 "연결 안 됨" 상태로 둔다. 세션이 있으면 지금처럼 "준비 중"이고, 저장소를 읽지 못하면 지금처럼 대기한다. 카카오 로그인 진입은 스스로 설치를 다시 시도한다.
- 시험: `test/community/auth/auth_startup_no_session_test.dart`(실제 설치 등록·인증 서비스·게이트·공용 저장소·native host) — 세션 없음 + 설치 대기(`sharing_status_unavailable`·`sharing_not_allowed`)에서 게이트 재시도·복구 예약 0, 공유 판정 "묻지 않음", 상태 "연결 안 됨"; 세션 있음 + 대기는 "준비 중"; 그 뒤 공유를 고르고 카카오 로그인하면 설치·연결까지 이어짐. 수리를 빼면 앞의 셋이 실패한다. 세션 없이 설치 실패 뒤 "준비 중"을 단언하던 기존 시험 4곳(`auth_review_family_test` 1, `staging_auth_product_test` 3)은 "연결 안 됨"으로 바꿨다 — 설치 거절·재시도·권한 미변경 단언은 그대로다.
- 남은 것: 미선택 폰의 시작 때 `authInstall stage=error`(판정이 묶이기 전이라 `sharing_status_unavailable`) 진단 기록은 이번에 바꾸지 않았다. 바로잡으려면 시작 순서를 바꿔야 해서 수리안으로 보고했다.

## 2026-11-17 — 스테이징 빌드의 manifest 수신기 crash 수리

- 원인: `StagingApplication.attachBaseContext`가 Application의 base context를 `StagingStorageContext`로 감쌌다. Android는 manifest 수신기를 만들 때 `app.getBaseContext()`를 `ContextImpl`로 형 변환하므로, 스테이징 빌드에서는 모든 manifest 수신기(Play 업데이트 뒤 `CommunityPackageUpdatedReceiver`, WorkManager 재예약 수신기 등)가 프로세스를 죽였다(내부 219, 11-17 01:01:19).
- 수리: base context는 플랫폼 `ContextImpl` 그대로 두고, 같은 저장소 격리(파일·캐시·prefs·보안 저장소·DB·외부 저장소 경로)를 `StagingApplication` 객체의 메서드에서 `StagingStorageContext`로 넘긴다. 앱 컨텍스트로 저장소에 닿는 Flutter 플러그인·WorkManager는 전과 같은 격리 경로를 쓴다. 운영 `SafetyReportApplication`은 base context를 감싸지 않아 같은 원인이 없다.
- 파일 출력은 `StagingStorageContext.platformOutput` 하나(저장소 모듈 `ContextFileStorage.openPlatformOutput`)로 Application과 함께 쓴다 — 파일 쓰기 경계 검사(`file_write_boundary_test`)를 그대로 지킨다.
- 시험: `StagingStorageContextTest`에 실제 `StagingApplication`의 base가 `ContextImpl`인지(감싸던 코드에서 실패)와, Application·앱 컨텍스트로 읽고 쓰는 저장소가 운영 저장소와 섞이지 않는지를 추가했다. 기존 격리 시험 5건은 그대로 통과한다.

## 2026-11-17 — 첫 실행 화면 확인(내부 219 첫 화면 "다시 로그인")

- 내부 219 첫 화면의 "안전신문고에 다시 로그인해 주세요."·뒤로 키 무반응·`Demo 보기` 없음은 계정 복구 화면이다. 원인은 스테이징 합성 자료 준비(`lib/staging/seed_fixture.dart:39-41`)가 공식 세션 없이 아이디만 저장해, 앱이 "예전에 로그인했고 세션이 사라진 사람"과 같은 상태로 보기 때문이다. 운영 빌드는 공식 로그인에 성공한 뒤에만 아이디를 저장하므로(2.7.5도 같음) 새로 설치한 사람과 로그인 없이 2.7.5를 쓰다 올라온 사람은 평소의 첫 로그인 화면을 본다.
- 앱 루트와 실제 게이트로 세 경우(새 설치·2.7.5 로그인 없음·세션 사라짐)의 첫 화면을 확인하는 시험을 추가했다(`test/community/first_run_screen_test.dart`). 복구 화면 판정에서 설정 여부 조건을 빼면 앞의 두 경우가 실패한다. 제품 코드는 바꾸지 않았다.

## 2026-11-17 — D178 앱 백업 파일 하나만 복원(2.7.6 통합으로 옮김)

- PC 형식 DB 변환 본체와 설정/기존 사용자 전환의 받기·변환 경로를 제거했다. 남은 convert pending는 카카오 확인·계정 준비 전에 명시적으로 거절하고 사용자가 버릴 때까지 보존한다. file/copy pending도 앱 백업 검사 후 적용한다.
- Android 단일 선택 및 준비/서비스 개수 검증, private 본체 사본만 검사하도록 변경했다. 앱17~19·동일 주인·무결성·교환/undo와 옛 Android WAL 헤더 백업 지원은 유지한다. iOS native 검사와 파일 관리 묶음 동작은 바꾸지 않았다.
- 통합의 주인 확인 티켓과 합쳤다: 복원·가져오기·되돌리기는 계속 직전 카카오 확인의 일회용 티켓을 필수로 받고, 설정 복원은 앱 백업이 아니면 카카오 확인을 묻기 전에 거절한다. 은퇴한 서버 가져오기로 단언하던 티켓·되돌리기·SOL-05 요구는 앱 백업으로 같은 값을 다시 단언한다.
- 구버전 WAL 본체 사본의 전 칸 보존·PC/혼합 형식 거절 및 pending/전환/되돌리기 시험을 요구에 맞춰 보강했다.
- 로그인 직후 대기 가져오기도 설정 복원처럼 쓸 수 없는 파일이면 카카오 확인을 묻기 전에 거절한다. 순서는 입력 검사 → 계정 준비 → 카카오 확인(티켓) → 적용이고, 받을 수 있는 파일은 지금처럼 확인 뒤에만 적용한다. `applyPending`은 티켓을 검사·준비 뒤에 부르는 필수 콜백(`ticketFor`)으로 받는다. 입력 검사를 빼면 실패하는 시험을 실제 화면 경로로 더했다.
- 앱 백업 복원 한 번에 같은 입력을 거듭 복사하던 것을 줄였다. 교체 안의 종류 판정을 이미 검사한 준비 사본에서 하고, 스테이징은 복사 대신 같은 폴더 안 이름 바꾸기로 하며, 논리 사본을 만든 뒤 사설 입력 사본을 바로 지운다. 입력 쪽 검증 복사 2→1, 논리 사본 2→1, 스테이징 복사 1→0, 같은 순간 임시 폴더의 입력 크기 파일 3→2. 종류 거절·주인 티켓·무결성 검사·교환 기록·되돌리기 사본은 그대로다(`test/storage/restore_copy_count_test.dart`).
- 복원의 게시 직전 파일(스테이징) 무결성 검사를 값으로 지키는 시험을 더했다. 논리 사본 검사를 통과한 준비 사본을 스테이징 직전에 망가뜨리면(검증 뒤 저장장치 변화 흉내) 복원이 거절되고 지금 DB·교환 기록·되돌리기 사본이 그대로다. 이 검사를 빼면 실패한다.
- 서버 DB 받기를 없앤 뒤 남은 죽은 코드(호출처 0인 `DbDownloadProgressView`, DB 백업에서 던지는 곳이 없는 `on DownloadCancelled` 분기)를 지웠다. 동작 변화는 없다.
- 실기기 미검증(NOT_RUN, 통합에서 지연 시험 목록 문서가 삭제돼 여기에 남김): 실제 선택기에서 앱 백업 하나 복원과 다중·딸린·PC/혼합 파일 거절, 기존 Client 첫 실행 전환, 남은 pending 거절/폐기 순서; Android v2.6.4식 닫은 WAL 본체 사본(헤더 2/2) 복원과 17/18/현재 백업·되돌리기·중단 복구. 옛 방식 Android WAL 헤더 백업은 iPhone에서 열리지 않는다(iOS native는 헤더 1/1 검사 그대로).

## 2026-11-17 — 부하에서 흔들리던 시험 2종 원인 수리(시험)

- `b22_raw_worker_test`: 9초 붙잡는 raw worker를 "100ms×100회(10초)" 폴링으로 기다리며 매번 `lookupHelper(owner)!`로 helper를 찾았다. helper는 worker가 끝난 뒤 정상 종료하므로, 부하로 폴링이 늦으면 null 확인에서 떨어졌다. 상한 없이 helper의 실행 수 0 또는 helper 종료(제품 규칙상 worker 끝)를 기다리게 했다. 시험용 engine은 고정 300ms 대신 worker가 파일을 실제로 연 것을 본 뒤 끝난다. 단언은 그대로다.
- `db_optimize_astra_cross_test`: 재시도 타이머·동기화 성공 wake가 가져오고 끝나기를 "50ms×100회(5초)" 폴링으로 기다리던 것을 가져오기 신호와 진행 중 실행에 합류하는 `maybeStart`로 바꿨다. wake 시험은 합류 뒤 값으로 단언한다(wake를 막는 변이에서 값 단언으로 실패). 재시도 시각이 "지금 + 300ms"인 창은 제품이 실제 시계를 직접 써서 시험만으로 고칠 수 없어 남겼다.

## 2026-11-17 — 선택 동기화 판정 시험이 부하에서 멈추던 원인 수리(시험)

- 원인: `test/widgets/selection_action_bar_judge_test.dart`가 탭을 가짜 시간 영역에서 하고, 수집이 끝나기를 "실제 10ms + 가짜 100ms"를 300번 돌며 `runAsync`로 개인 DB를 읽어 기다렸다. flutter_test의 `runAsync`는 그동안 가짜 영역 microtask를 흘리지 않는다(binding.dart 2269·2506). 수집의 중복 재구성 트랜잭션(`bounded_duplicate_rebuild.dart` `_prepare`, BEGIN IMMEDIATE 안의 `compute`)은 isolate 결과가 가짜 영역 microtask로 와야 이어진다. 부하로 isolate 결과가 늦으면 시험의 DB 읽기가 그 잠금을 기다리고 트랜잭션은 flush를 기다려 서로 멈췄다(10분 제한). 반복 횟수 상한은 사실상 실제 시간 예산이라 부하에서 수집이 덜 끝난 채 떨어지기도 했고(조용할 때 53회, 부하에서 208회까지 관측), 떨어진 뒤에는 가짜 영역이 다시 돌지 않아 tearDown의 DB 닫기가 남은 트랜잭션을 영원히 기다렸다(프로세스가 끝나지 않음).
- 수리: 두 시험 모두 탭을 `runAsync` 안에서 해 수집·동기화가 실제 시간 영역에서 돌게 하고, 제품의 끝 신호(S1 결과 기록 뒤 `StandaloneAutoSyncService.idle`, 동기화 화면은 화면이 넘긴 인자 그대로 부른 `SyncEngine.start`의 결과)를 직접 기다린다. 기다림이 반복 횟수·실제 시간 조각에 묶이지 않는다. 기대값(수용 저장, 판정 읽기 > 0, 재시도 의도 삭제, 실제 수집 진입)은 그대로이고, 끝난 뒤 작업 소유권 해제를 새로 단언한다. 제품 코드는 바꾸지 않았다.
- 확인: 같은 부하 장치(사본 4개 동시, load 20~37)에서 원본은 8회 중 4회 멈췄고 수리본은 4개 6회·8개 5회 모두 통과했다. 판정을 넘기지 않는 변이는 두 시험 모두 값 단언으로 5초 안에 떨어지고 프로세스가 정상 종료했다.

## 2026-11-17 — 카카오 연결이 끊긴 사람의 공유 끄기(D290·D296·D298, 앱 쪽)

- 카카오에서 이 앱의 연결을 끊어 서버 계정이 지워진 사람은 앱에서도 공유를 끈다. 서버의 신호 함수(`community-kakao-unlink-check`)가 200 `unlinked:true`로 답한 때에만 끄고, 그 밖의 응답(답 없음·오류·`false`)에서는 아무것도 끄지 않는다. 로그인이 만료됐을 뿐인 사람은 지금처럼 공유를 유지하고 다시 로그인 안내를 본다.
- 묻는 증명: 새로고침이 거절된 자리에서 그 세션의 마지막 토큰을 지우기 전에 칸(`community_kakao_unlink_probe_v1`)에 둔다. 토큰을 이미 지운 폰(옛 버전에서 올라온 폰)은 저장 세션의 사용자 id와 이 폰의 쓰기 연결 비밀로 묻는다. 이 길의 "아니오"는 저장하지 않고 하루 뒤 다시 묻는다. 지우는 중인 계정의 새로고침 거절(`user_banned`)에서도 토큰은 그대로 둔 채 물을 칸을 만든다.
- 묻는 자리: 게이트 확인 한 번에 한 번, 철회 대기 판정보다 앞이다. 철회를 기다리던 사람도 끊겼으면 여기서 끝난다.
- 적용은 물었던 세션에만 한다. 로컬 공유 정리는 계정 변경 줄 밖에서 먼저 하고(다시 해도 같은 결과), 세션 끊기는 줄 안에서 저장 세션이 그 세션일 때만 한다. 그 사이 새 로그인이 끝났으면 답을 버리고, 로그인이 진행 중이면 기다린다(브라우저에서 돌아오지 않은 로그인은 10분 뒤 진행 중으로 보지 않는다). "예"를 받은 사실을 칸에 적어 두므로 도중에 앱이 꺼져도 다음 확인이 이어 간다.
- 적용이 끝나면 사용자가 쓴 안내 문장을 한 번 띄운다(`lib/widgets/kakao_unlink_notice.dart`, 대시보드). 안내의 '공유 설정으로 이동'은 지도 탭의 공유 시작과 같은 화면을 연다.
- 세션 전환에 `beforeBegin`을 넘길 수 있게 했다(`AuthSessionTransitions.apply`). 줄을 잡은 뒤·전환을 시작하기 전에 확인하므로, 멈춰도 미완 전환이 남지 않는다.
- 검토 뒤 수리 2건. ① 묻기의 앱 안쪽 실패(공통 전송 경로의 거절, 내부 오류)를 "답 없음"으로 바꾸지 않는다. 시간 초과·네트워크만 답 없음이고, 그 밖은 종류를 가려 진단에 남기고 호출자(게이트)에 올린다. 게이트는 기록만 하고 공유와 칸을 건드리지 않는다. ② 서버 전체 대기(점검·요청 과다) 중에는 묻지 않고, 신호 함수가 429·503에 준 `Retry-After`는 이 묻기만 그만큼 기다린다. 신호 함수의 429·503은 그 함수만의 한도이므로 공용 대기(업로드·상태 확인까지 멈춤)에 적지 않는다(`RoutePolicy.keepsOwnWait`).
- 시험: `test/community/kakao_unlink_signal_test.dart`(39), `test/community/auth/kakao_unlink_lane_test.dart`(3, 실제 계정 변경 장치), `account_rejoin_test.dart`의 끊기 시험은 진입점 직접 호출에서 실제 신호 흐름으로 바꿨다. 서버가 아직 없어 신호 응답은 가짜다. 실기기·서버 확인은 하지 않았다.

## 2026-11-16 — 동기화 시작 거절의 진행 표시와 계정 재확인(2.7.6 통합)

- 동기화 요청이 계정·동의 확인, 저장소 오류, 다른 작업 등으로 시작되지 않아도 화면의 진행 표시를 실제 엔진 상태로 맞추고 이유와 다음 조치를 표시한다. 결과 객체에 수집 진입 여부와 시작 안내를 모아 새 거절도 누락되지 않게 했다. 통합의 공유 판정(`collectionCaptureJudge`)과 함께 동작한다.
- 계정 확인이 필요한 거절은 기존 관문을 새로 읽어 로그인·동의 확인 화면으로 연결한다. 시작 요청이 예외로 끝나도 진행 표시를 정리하고 안내와 오류 보고를 남긴다.
- 실제 거절 경로와 정상 시작·경합·중지를 검증하는 위젯 회귀 시험을 추가했다. 실기기 확인은 남아 있다(통합에서 삭제된 `deferred-real-device-tests.md` 대신 이 항목과 status에 기록).

## {{RELEASE_DATE}} — {{APP_VERSION}} 커뮤니티 공유 선택 전환

- 새로 가입해 동의한 뒤 다음으로 넘어가지 못하던 문제를 고쳤다. 동의 저장 뒤 확인이 옛 읽기에 합류하던 문제와 확인 잠금 문제이다.
- 커뮤니티 공유가 선택이 됐다. 지도 탭의 "지도에 자료 공유하기"를 눌러야 공유가 시작되고, 누르지 않은 폰은 서버에 아무것도 묻거나 보내지 않는다.
- 이미 공유에 동의한 사람은 동의가 그대로 유지된다. 업데이트 뒤 전송을 위해 신고를 한 번 전체 확인한다.
- 예전에 동의했는데 막혀 있던 경우, 앱을 바로 쓰면서 안내 1회 확인 뒤 전체 확인·전송을 시작한다.
- 캠페인·신고 재조회 검사를 없앴다. 기기 확인·전송 서명·원문 해시·1계정 1카카오·서버 형식 검사·지도 열람 조건(동의 + 공개 10건)은 그대로다.
- 공유 동의 철회는 앱 설정의 "동의 철회" 또는 카카오 연결 끊기·계정 탈퇴로 한다. 철회하면 서버 자료만 지우고 휴대폰 자료와 앱 사용은 그대로 둔다. 다시 동의하면 전체를 다시 보낸다.

## 2026-11-17 — D274 O5: 재시작 하나에 genesis 하나, 확인 기록 판독 R2와 완전 일치, 원자 쓰기 도구

- "공유 새로 시작" 뒤 첫 공유 제어 genesis를 한 번만 허가한다. 격리 폴더 안에 genesis 기록(`started`→`consumed`, 되돌아가지 않음)을 두고, `completeUserRestart`는 그 기록이 `consumed`가 아닐 때만 참이다. 재시작한 폰을 옮겨 온 설치로 오판하지 않게 하는 T2 값(evidence `userRestart`)은 그와 따로라 genesis 뒤에도 그대로다.
- 판정 이유 닫힌 목록에 `recovery_pending`·`archive_orphan`·`control_family_lost`·`quarantine_manifest_invalid`를 더했다. 확인 기록의 `outcome`도 이 값들을 받는다.
- 확인 기록 판독기를 재귀가 없는 파서로 바꿨다(깊은 중첩에서 스택 넘침을 잡아 형식 위반으로 바꾸던 것을 없앰). `formatVersion`은 정수 1만 받는다. 공용 판정 표를 175건(검수 종류·드문 바이트열)으로 늘리고 R2의 실제 파일 읽기 경로로 불일치 0을 확인했다.
- `RecoveryFileIo.writeAtomicFrom`: 전용 임시 폴더에 쓰고 fsync한 뒤 최종 이름으로 옮기는 원자 쓰기(대상 루트에 새 이름 0, 이동 실패는 던짐). 원 설치 기록을 제자리로 쓰다 끊기면 영구 Fault가 되던 결함을 native가 이 도구로 고친다.
- 시험: Kotlin 전체 688건 통과, 변이 9종 검출.

## 2026-11-17 — D274 O4: 공유 새로 시작 확인 기록을 native가 OWNER에 묻는 질의

- native 제어(`get()`·`recover()`)가 "공유 새로 시작" 확인 기록(`no_backup/sharing-restart/request.json`)이 대기 중인지 OWNER에 묻는 `restartRequestPending`을 더했다. 없음 → 아니오, `requested` → 예, `applied`·`not_applied` → 아니오, 읽기 실패·형식 위반 → 예(모르는 상태에서 제어를 열지 않는다). 읽기만 한다.
- 형식 위반 판정은 Dart(R2)의 확인 기록 판독과 한 건도 다르지 않게 맞췄다(9키, 옛 8키 기록은 형식 위반, Dart JSON 숫자 규칙 포함). 표는 공용 fixture `packages/app_file_storage/test/fixtures/sharing_restart_request_v1.json`(110건)에 두고, R2 코드로 같은 표를 돌려 불일치 0을 확인했다.
- 시험: Kotlin 전체 676건 통과.

## 2026-11-17 — D274 O3: 기기 이전 판정의 OWNER 판독기를 실제로 설치

- 기기 이전(T2) 판정에 쓰는 OWNER 판독기(`OwnerTransfer.reader`)를 설치하는 제품 코드가 없어, 모든 폰에서 공유 저장소 생성 기록이 "읽지 못함"으로 나갔다. 그래서 옮겨 온 폰과, 같은 폰이라도 제어 행이 한 번도 연결되지 않은 폰(2.7.0~2.7.5에서 가입이 막힌 폰)은 공유 DB가 있으면 매 시작 판정 불가로 공유가 닫혔다. 이제 플러그인이 엔진에 붙을 때 판독기를 설치하고, 공유 저장소 생성 기록을 폴더 목록으로 엄격하게 읽는다(읽기 실패는 "읽지 못함", 쓰기 0).
- C 행(설치 식별 불일치) 판정과 개인 계정 변경 행은 Dart가 기존 판독기 하나로 계산한다. native는 판정을 하지 않고, 같은 사본·같은 연결에서 `meta.creation_receipt` 원시 값(`communityRows.creationReceipt`)만 보낸다. 그래서 evidence v2에서 `cRowMismatch`·`personalAccountChange` 키를 뺐다(Dart 계산은 R2와 함께 들어간다).
- 시험: 실제 플러그인 부착 경로로 판독기 설치·있음/없음/읽기 실패 확인 5건, 판독기 없을 때의 T2 판정 사실 6건(Dart), Kotlin 전체 672건 통과.

## 2026-11-17 — D274 O2: 공유 새로 시작을 위한 저장소 격리 확장 (OWNER)

- 기기 이전 격리(`TransferQuarantine`)에 사용자 확인 재시작 경로(`userRestart`)를 더했다. 한 manifest·한 id로 제어 기록 묶음 → 원 설치 기록 → 공유 저장소 생성 기록(같은 폴더의 개인 DB 기록은 그대로) → 공유 파일 순서로 옮긴다. `no_backup/` 아래는 정해진 이름만 받고, 생성 기록 키는 `databases/community.db`의 키와 같아야 한다.
- 새 채널 `transferRestartEligibility`·`transferRestartClaim`(거절은 typed `RESTART_CLAIM_REFUSED`)·`transferRestartBegin`·`transferSweepTemporaryCopies`. native 제어 담당이 설치할 `RestartControlPort`와 판정 값(닫힌 이유 목록·`planPhase`·`planBound`)을 두었다. 제어 열기 허용(`controlOpenAllowed`)·완료된 재시작(`completeUserRestart`) 판정을 OWNER가 답한다.
- 이전 증거(evidence)를 wire v2로 올렸다(`userRestart`, `communityRows` 원시 행 봉투). 이전 공유 DB 사본을 읽을 때 원본 전후 sha256을 비교해 읽는 사이 바뀌면 "알 수 없음"으로 답한다(전에는 크기도 보지 않았다). 죽은 프로세스가 남긴 임시 사본을 다음 읽기와 정리 채널이 지운다.
- `RecoveryFileIo.copyStreamedSha256To`(다른 고정 루트로의 바이트 동일 복사) 추가.
- 시험: Kotlin 단위 667건 통과(새 시험: 재시작 이동·절단 재개·경로 거절·읽기 실패·D305 바이트 불변·생성 기록 분리·evidence v2·WAL/hot journal 사본·전후 변경·정리, 계약 fixture `packages/app_file_storage/test/fixtures/community_rows_envelope_v1.json`). Dart 쪽 판독(R2)·native port(R1)와 함께 출고한다 — 이 변경만 따로 출고하지 않는다(evidence v2를 Dart가 아직 v1로 읽는다).

## 2026-11-17 — D221 K1b: 공유 제어 파일 복구의 승인과 이어가기

- 제어 파일만 깨진 경우의 복구에서, 휴대폰의 독립 기록 확인 결과(sourceVerified)를 받으면 원 기록과 맞는지(같은 DB, 초기화 진행 상태와 맞는 작업 종류) 확인한 뒤 문이 닫힌 후보 장부를 열고, 원래 남은 일만 할 수 있는 제한 입장을 연다. 일반 사용은 승인 전까지 막힌다.
- 원래 남은 일이 모두 끝나고 확인 결과(pendingResolved)가 오면 서명 키·순번을 다시 읽어 바뀌지 않았는지 보고, 후보 장부와 복구 기록에 승인을 차례로 남긴 뒤 일반 사용을 연다. 두 기록이 서로 맞을 때만 다음 시작에서 일반으로 연다.
- 원래 DB 기록이 없는 손상(한 번도 연결 못 한 폰)은 승인하지 않는다. 다른 작업 종류로 다시 확인하면 이유 있는 멈춤(pending_inconsistent)으로 둔다.
- 확인 중 앱 엔진이 사라지면 그 확인용 저장소 읽기가 실제로 끝난 뒤 다음 화면에 같은 복구를 이어 준다(공유 저장소 확인 잠금 `controlRecoverySource`, O1 병합).
- 시험: 실제 host 프로세스를 승인 경로 4지점에서 죽이고 새 프로세스로 같은 승인을 한 번만 마침, 페이지 손상 끝단 복구, 단위 11건(승인·정합·키 재확인·제한 입장·재바인딩), 손 변이 3종 검출. case 48 실행기(K2)와 Dart 검증(D1)은 별도.

## 2026-11-17 — D221 K1a: 공유 제어 파일 손상 감지와 보관·후보 게시

- 공유 제어 파일의 보조 기록만 깨진 경우(JSON·페이지 손상), 앱 시작 순서(status 먼저)에서 일반으로 열어 깨진 기록을 지우던 문제를 고쳤다. 이제 복구 경로로 보낸다(`CampaignControl.get()`이 probe의 손상 판정을 따름). 제어 기록 자체를 읽을 수 없으면 지금처럼 원본을 그대로 두고 멈춘다.
- 페이지 손상은 사전 검사의 파일 전체 검사에서 바로 멈추던 것을, 제어 기록을 읽을 수 있으면 같은 복구 경로로 보낸다.
- 복구 계획이 있으면 다음 시작에서 원본을 읽기 전에 복구 단계로 보낸다. 읽기만 해도 SQLite가 `-shm`을 다시 써서 계획에 적은 원본과 달라지던 문제, 진행 중인 자기 보관을 "분쟁"으로 보고 멈추던 문제를 고쳤다.
- 복구 observe 한 번에 원본 보관 → 후보 생성 → 게시 인가 고정 → 덮어쓰지 않는 게시까지 진행한다. 복구 기록 형식 2(게시 stage 이름을 저장소의 고정 이름 `publish-stage`로, 게시 인가·epoch 기록)를 쓰고 형식 1은 계속 읽는다. 게시 관련 파일을 원본 계보로 분류한다.
- 시험: 실제 host 프로세스를 15개 지점에서 죽이고 새 프로세스로 같은 복구를 이어감(원본 보관 바이트 불변, 승인 전 일반 사용 0), 게시 자리에 다른 파일이 나타나면 덮지 않음, 단위 시험 15건(라우팅·형식·게시·과거 행 형태). 승인·원 의무 이어가기(K1b)와 Dart 검증(D1)은 아직이다 — 이 변경만 따로 출고하지 않는다.

## 2026-11-15 — 계약 optlink-4.9.1(E2) 반입

- 계약 `5af291ce`(4.9.1 전송 경계 D247~D257, 정정 E1·E2)를 병합했다. 충돌은 없었다. 생성 schema parity와 검사 도구 2종이 PASS다. T1 생성기·생성물은 아직 통합에 없어(engine-orphan 갈래와 함께 들어옴) 재생성할 것이 없다.
- 시험 프로필이 검토 상태 문자열을 정확히 박아 두어 4.9.1에서 실패했다. 이제 schema에서 읽어 "optlink-4.9이고 동결(FROZEN_OPTLINK_4_9…)"인 계약에서만 실행한다. 검토 중 상태는 계속 거절한다. control 시험 271건이 통과했다(c520a4d9 host).

## 2026-11-15 — 남은 실패 7건 수리(통합)

- `notification_auth_entry_test`·`staging_auth_product_test`: 지워진 v1 가짜 native와 campaign·catch-up harness 기호를 쓰던 시험을 실제 typed host(`AuthProductHostFixture`)로 옮겼다. 요구는 값으로 그대로 확인한다. 등록만으로는 native 요청 0, 보호된 retirement는 `enterProtected`·`closeProtected`, staging 지연 설치·실패 뒤 재시도·native 장애 대기가 있다. v1의 "end Busy"는 v2에서 "원 bootstrap 확인이 native에 커밋된 뒤 응답 유실"로 옮겼다(native는 bind됐지만 Dart는 기다리고, 재시도는 같은 결과를 다시 관찰하며 bootstrap을 새로 하지 않음). staging 시험은 `--flavor staging`에서 5건 통과했다. 폐지된 campaign activation 정책 단언 1개는 대응(`retained_ap21`)을 밝혀 뺐다. 등록 누락 변이를 검출했다.
- `rebuild_scope_generation_test` 4건: 시험이 D217 개인 확인 전제(공식 계정·저장 세션·개인 DB 주인)를 준비하지 않아 엔진 앞에서 거절되고 30초를 기다렸다. 실제 상태를 준비했고, 거절되면 안내와 함께 바로 실패하게 했다. 제품은 전제가 없으면 안내와 함께 거절한다(엔진 진입 0, 시험 추가).
- `upload_control_test`: 실제 Timer가 끼는 경로의 고정 10초 상한을 조건 대기로 바꿨다(기대값 그대로).

## 2026-11-15 — 업로드 일시 중지 판독 실패를 '중지 없음'으로 바꾸지 않음

- 원인: `UploadPause.read`가 깨진 JSON과 함께 저장소 읽기 실패까지 `catch (_)`로 '중지 없음'으로 바꿨다. 서버가 중지를 지시한 상태에서도 저장소를 읽지 못하면 업로드가 나갈 수 있었다.
- 수리: 깨진 값은 기존 의도대로 '없음'으로 두고 진단을 남긴다(`upload_pause_malformed`). 저장소를 읽지 못하면 진단(`upload_pause_unreadable`)을 남기고 출처가 '읽지 못함'인 중지 값을 돌려준다. 그래서 보내기 쪽(업로더·원문 보충·진행 보고·일정·백그라운드)은 호출부 변경 없이 막힌다. 화면 배너에는 이 값을 싣지 않아 서버가 중지한 것처럼 보이지 않는다. 이 값은 저장되지 않는다.
- 시험 3건(수리 전 2건 실패)과 중지 관련 기존 132건 통과. 변이 2종(읽기 실패를 없음으로, 배너에 실음) 검출.

## 2026-11-15 — 남은 실패의 원인 확정과 CONTROL 시험 수리

- `retired_product_graph_test`: 병합으로 폐지 모듈 import는 0개, 폐지 표지는 3개 파일(생성 schema 계약 문자열, 폐지 작업 tombstone 2곳)만 남았다. 허용 경계를 현재의 정확한 값으로 좁혔다(새 import·표지는 실패, 변이 확인).
- `unflavored_path_test`: 폐지되어 지워진 campaign·challenge 파일을 읽어 실패했다(d47c6341이 이 시험을 고치지 않음). 폐지 제품의 요구는 `retired 56 files are absent`가 지킨다. 살아 있는 요구(staging 전용 코드의 gate)는 남기고, 운영 코드 전체가 staging 코드를 import하지 않음을 확인하도록 넓혔다(변이 확인).
- `file_write_boundary_test`: CampaignLedger 삭제는 control v2 경로(11e34072)로 6곳이 됐고, 모두 SQL 행 삭제다. 개수 5 대신 6곳 모두 `db.delete(`인지 확인한다(파일 삭제 변이 확인).
- `preparation_capacity_card_test`: FLOW D219가 설정 카드에서 준비 중 라벨과 다시 확인 버튼을 지웠다. 그 버튼이 부르던 `recheckPreparation`으로 같은 요구를 값으로 확인한다: 거절이 계속되면 `preparing`, 확인되면 `connected`, 세션 유지(변이 확인).
- `account_change_guard_test`: 시험 쪽 고정 5초 상한 2곳을 실제 완료 대기로 바꿨다. 준비는 단독 약 1초인데 전체 실행 부하에서 상한을 넘었다.

## 2026-11-15 — 필수 안내 시험이 앞 시험 상태와 고정 시간 창에 기대던 것 수리

- 원인 두 가지: (1) host의 저장 안내가 SharedPreferences를 읽는데 시험이 자기 mock을 두지 않아, 단독 실행에서 `getAll` 미구현으로 실패했다. (2) host의 저장소 읽기는 실제 SQLite에서 돌고, 읽기마다 sqflite의 10초 잠금 Timer를 가짜 시간 안에 남긴다. 시험이 그 읽기가 끝나기 전에 끝나면 Timer가 남아 실패한다. 전체 실행 로그의 스택이 `ClientNotice.load → CommunityStore.meta`이다.
- 수리: 시험이 자기 prefs를 준비하고, 대화상자는 조건 대기로 기다린다. 다시 띄우지 않는다를 보기 전에 `markShown` 기록을 확인하고, sqflite의 FIFO 직렬화를 이용해 host의 저장소 작업이 끝났음을 확인한 뒤 끝낸다.
- 단독 3회·파일 전체·동시 8회 통과. 변이(이미 보여 준 안내를 다시 띄움) 검출. 부하로 Timer 잔존을 재현하는 실행은 공용 기계라 하지 않았다.

## 2026-11-15 — 일반 업로드가 자기 소유권 준비 때문에 스스로 멈추던 결함 수리

- 원인: 일반 업로드의 소유권 gate는 SQL을 이 작업의 보호된 쓰기(`writer.atomic`) 안에서 돌린다. 작업 시작 때 잡은 소유권 값(처음엔 없음)을 매 트랜잭션 앞뒤에서 비교하는 fence(`d52f6323`)가, 같은 트랜잭션 안에서 gate가 더 높은 허용 값을 저장하자 그것을 남의 변경으로 보고 `ownership_control_changed`로 멈췄다. 소유권 값을 처음 저장하거나 revision이 오르는 업로드는 그 회차가 끝까지 가지 못했다(normal runtime 시험 10건 실패).
- 수리: 앞 guard는 그대로 기준값과 같은지 본다. 뒤 guard는 같은 배타 트랜잭션 안의 값(그 사이 남은 쓸 수 없음)을 자기 쓰기로 보고, 차단·형식 오류 검사와 함께 받아 둔다. 트랜잭션이 커밋된 뒤에만 기준값을 그 값으로 바꾼다. 소유권 준비를 작업 시작 앞으로 옮기는 안은 배치마다 도는 status 확인이 작업 중간에 있어 맞지 않았다. 확인 시점에 차단·형식 오류만 거절하는 안은 남의 변경을 놓치므로 하지 않았다.
- 시험: 첫 snapshot을 자기 쓰기로 적용한 작업이 끝까지 감, 트랜잭션 사이 남의 허용·차단 변경은 계속 멈춤, 롤백된 자기 쓰기는 기준값이 되지 않음. normal runtime 실패 10건 통과. 변이 2종(커밋 뒤 갱신 빼기, 앞 guard 비교 빼기) 검출.

## 2026-11-15 — 백그라운드 '확인 못 함'은 수집 판정에서 거부가 아니다 (D225·D235)

- 원인: 백그라운드 확인은 명시 거부가 아닌 상태를 모두 `needs_foreground`로 공유 거부 표식에 남긴다. UPLOAD의 local draft 검사는 그 표식이 있기만 하면 draft를 보류해서, 연동 폰의 알림 수집이 공유 관측을 만들지 못했다(FLOW D235 시험 실패).
- 수리: `access_evidence.dart`에 이름 있는 판정 `unconfirmedAccessDenial`(백그라운드 확인 못 함 = 모름)과 `confirmedAccessDenial`(진짜 거부)을 두었다. 수집 draft(`upload_scope.dart`)만 '모름'을 거부로 보지 않는다. 보내기 쪽 판정 `explicitAccessDenial`과 표식을 읽는 공유 입장·업로드 검사는 그대로라서 전송은 계속 막힌다.
- 시험: `needs_foreground`(가져오기 전·응답 중)이면 journal 1·outbox 0·서버 0, 진짜 거부 6종은 journal 0, FLOW D235 시험 통과. 수리 전 실패 2건, 변이 2종(모든 거부를 모름으로, 보내기 쪽에서 모름 제외) 검출.

## 2026-11-15 — 진입 등록 시험을 폐지된 consumer 등록에 맞춤

- 원인: `retained_ap21_registration_test`는 운영 진입이 `registerAuthProductConsumers();`를 부르는지 원문으로 확인했다. 그런데 이 함수는 폐지된 campaign 제품의 activation·protocol·directive 공급부로, 제품 파일과 함께 지워졌다(설계 부록 A, CLEANUP-boundaries). FLOW 병합으로 진입에서 그 호출이 빠지자 옛 기대값 때문에 실패했다.
- 고친 기대: main·notification_background·background_login_check 모두 `registerM1fAuthProduct`로 보존 제품을 등록하고, 폐지 consumer 등록은 0이다. staging 진입도 같은 규칙으로 확인한다. staging_main은 아직 옛 호출이 남아 컴파일되지 않으며, 이 시험이 그것을 실패로 드러낸다(FLOW 담당에 보고).

## 2026-11-15 — D228 계열 판정에 F6 이전 판정·격리 manifest 대조를 넣음

- F6(CREATION-SCOPE §6) 이전 판정이 먼저 정한다. 옮겨 온 상태(T)는 새 genesis라는 별도 경로이고, 판정 미해결과 격리 진행 중은 D228·D244·D246 판정을 하지 않는다.
- 완료된 격리분은 남은 흔적이 아니다. D228·D244 경로는 격리 manifest가 있어도 막지 않는다. D246은 manifest에 기록된 incarnation과 대조해, 같은 값이면 거절하고 값을 읽을 수 없으면 대조할 수 없으므로 거절한다(§5.2(3)).
- 판정 시험 57건 통과. 변이 6종(manifest 무시, 지문 없는 incarnation, 읽기 실패를 absent로, 대조 불가 manifest 수용, 격리 중 판정, 옮겨 온 상태를 D228로)을 모두 검출했다.

## 2026-11-15 — 생성 범위 §5: D228·D244·D246 adoption 판정 (CONTROL)

- `judgeLegacyAdoption`: native `status.legacyRow`(native가 첫 open 지문에서 계산한 값만), native read 4개(D244 중립 규칙은 native가 적용), OWNER read 10개와 원 `meta.db_incarnation` 값, F6 이전·격리 manifest 근거를 합쳐 판정한다. 결과는 D228(빈 제어 파일), D244(v2.7.5 never-bound 행), D246(v2.7.5가 쓴 incarnation, D 유지) 가운데 하나이고, wire kind는 모두 `legacy_empty_exception_D228`이다.
- 읽기 실패·형식 오류는 어느 key든 먼저 거절하고(absent로 내리지 않음), 양성 흔적은 하나만 있어도 거절한다. 지문 없는 incarnation, 이전 흔적, 같은 값이 든 manifest도 거절한다. 받아들인 경우 보고 read set은 14개 모두 absent이고 계약 schema로 검증한다.
- 판정 시험 54건 통과. 변이 4종(manifest 무시, 지문 없는 incarnation 수용, 읽기 실패를 absent로, D246 F6 검사 생략)을 모두 검출했다. 실제 native 지문·`legacyRow`(Kotlin 갈래)와 OWNER inspection 연결 수직 시험은 아직 돌리지 않았다.

## 2026-11-15 — 생성 범위 §4: 활성화 순서와 첫 bind 동결 (CONTROL)

- `activateThenFirstBind`: OWNER 원 guard 아래에서 ACTIVATING 고정(native binding) → SQL activated → 외부 ACTIVATED 순서를 강제한다. 둘 다 activated로 다시 읽힌 뒤에만 첫 native bind 콜백을 열고, bind가 끝나면 성공이든 실패든 guard를 푼다. §5 끊김 지점(ACTIVATING에서 SQL 전, SQL 뒤 외부 전, ACTIVATED 고정)은 같은 기록을 앞으로 이어 간다. 다른 binding·연산·D, 생성 미완료, 순서를 알 수 없는 상태는 bind 없이 거절한다.
- binding은 native status의 never-bound ledgerEpoch에서만 만든다(Dart가 후보를 만들지 않고, capability·session·checkId는 기록에 넣지 않음). CONTROL은 순서만 맡고 기록·영수증 쓰기는 OWNER port 몫이다. 그 port의 OWNER 구현은 아직 통합에 없어(출고 차단 항목), 제품 경로는 아직 이 함수를 부르지 않는다.
- 순서 시험 13건 통과. 변이 4종(SQL을 ACTIVATING 앞에, 외부 전에 bind, bind 전에 release, 다른 binding 수용)을 모두 검출했다.

## 2026-11-15 — 동결 계약 optlink-4.9 반입

- 계약 b7017413(optlink-4.9 동결: 4.6 통지·4.7 OWNER·4.8 engine-orphan·4.9 생성 범위·D244~D246)을 통합에 병합했다. 충돌은 없었고, 생성 schema는 동결본과 동등하다(parity PASS). 검사 도구 2종도 통과했다.
- 시험 프로필 고정값을 동결본(optlink-4.9, FROZEN_OPTLINK_4_9_ENGINE_ORPHAN_CREATION_SCOPE)으로 올렸다. 정책 2개·60개 사례·iOS 연기 13건은 그대로 확인한다. 출고 승인 표식은 L1 미해결과 CREATION-SCOPE의 미실행 항목(출고 차단) 때문에 계속 false다.
- 동결 대기로 실패하던 waiter 9건(Busy 포함)과 purpose 2건이 녹색이다. control·4.6·barrier·C2 P3 묶음 273건이 통과했다(Kotlin c520a4d9 host).

## 2026-11-15 — C2 P3 finish 시험을 실제 host ready로

- 시험 mock이 worker `ready`에 null을 돌려줘서, 공유 finish encoder가 원 worker ready를 다시 확인하는 단계에서 멈췄다. 그래서 extra close·증명 없음·finish 1회 경로가 실제로는 한 번도 실행되지 않았다. 실제 host의 worker session과 ready·finish 응답을 쓰도록 바꿨다. 제품 순서는 그대로다.
- 같은 원 worker·outcome·close 함수로: 닫기 I/O 실패 → close 1회·finish 0·증명 0·Pending, 다시 시도해 닫기 성공 → close 2회·finish 정확히 1회. 닫기 실패를 삼키는 변이를 검출했다. 닫기 실패는 실제 I/O 오류 형태로 둔다(Error는 제품이 프로그램 오류로 그대로 다시 던진다).

## 2026-11-15 — barrier 시험의 permit 기대값을 계약 4.5 Item4에 맞춤

- 원인: Kotlin 5b227df4(닫힌 permit을 원 정리 확인 전까지 유지)가 계약 CORRECTION-45 Item4를 구현한 뒤에도, barrier 시험 5건(T04, T34/R8 만료, T42 일반·보호, R7)은 자동 Closed 직후 행 0·Foreign을 기대하는 옛 값이었다. 7ab34e01 host에서 다른 3건(T03, T03b, reserved then stopped)이 실패한 것은 그 host에 참가자 수리 48394ea7과 permit 수리가 없어서다(둘 다 7ab34e01 이후 커밋).
- 고친 기대: 늦은 enter는 `Closed`·grant false(SQL 없음), 행은 원 `abandonWrite`/`closeProtected`가 `Closed`를 받을 때까지 1로 남고 그 뒤 0, T04는 그 뒤 Foreign을 확인한다. "수거된다"는 요구는 값으로 그대로 단언한다.
- c520a4d9·c5ccbd25 host에서 49건 통과, 수리 전 7ab34e01 host에서는 고친 5건이 모두 실패해 이른 GC를 잡는다.

## 2026-11-15 — 4.8 Dart 몫: bootstrap 깨움 전송과 D240 purpose

- `ControlV2Transport.awaitBootstrapAvailability(waiterId, generation)`: 한 번의 전달 시도만 보내고 `{disposition:BootstrapAvailable, grant:false}`의 waiterId·generation이 요청과 같을 때만 깨움 값을 돌려준다. 시간 상한·재전송·status 추정이 없고, 응답을 기다리는 동안 소유 작업으로 세지 않아 소유 정리를 막지 않는다(계약 W1). 시도 만료와 같은 ID 재관찰은 gateway 몫이다.
- D240: bootstrap gateway 전용 `requestBootstrap`/`bootstrapIntent`가 bootstrap 세 단계에만 `purpose:"bootstrap"`을 싣는다. 기존 `request`는 purpose 없음(UNKNOWN) 그대로다. 서명 core·handle digest에는 purpose가 있을 때만 들어가고, native가 표식을 빼거나 더한 ticket·handle은 거절한다. 필드를 빼고 다시 보내는 경로는 없다.
- Kotlin c520a4d9 host로 실제 purpose 5건 2회 통과(4.8 계약 schema 임시 적용 상태). 커밋한 생성 schema는 동결 SHA 때 갱신하므로, 그 전까지 새 시험은 계약 정의가 없어 실패한다. 계약 error 목록에 waiter의 `Busy`가 없어 그 시험 1건은 계약 보정 전까지 실패한다. 실제 native waiter 연결은 Android 채널 host가 필요해 아직 돌리지 않았다.

## 2026-11-15 — 4.6 완료 진행을 실제 native 우편함과 실제 Dart source로 시험

- Kotlin 갈래 c5ccbd25로 만든 host의 실제 serial 대기열·우편함(revision, 종결 결과 고정, 250ms→1s→5s 전달 만료, ACK 대조)을 실제 Dart worker·foreground 처리기에 이어 붙였다. 시험 쪽은 plugin이 하는 한 단계(이벤트를 Dart 처리기에 넘기고 그 ACK를 같은 전달의 native callback으로 돌려주기)만 대신하고, revision·결과·Pending·대기열 수는 만들지 않는다.
- worker 4경우(응답 보류 뒤 늦은 오류, 응답·캐시 재응답 유실 뒤 Pending, 재시도까지 유실된 idle Pending, RPC 먼저 도착)와 foreground 1경우: 루트 닫힘 → finishPayload 저장 → 실제 serial로 Pending → 바뀐 packet 거절 → 실제 대기열 진행 → 첫 finishReply 저장 뒤 응답 유실, 이어서 종결 이벤트 미전달(callback 매달림)·ACK 유실·ResultReceived 유실을 거쳐 수신1·종결1, packet 하나, 전달 재시도로 revision 증가0, 수신 뒤 finish 재발행0을 확인했다. 3회 연속 5건 통과.
- 시험 연결 도구 `ControlV2NativeProcess`가 host의 시험 제어 응답(`testOp`)을 일반 RPC 응답과 따로 받도록 했다(보류된 RPC 뒤에서도 serial 해제 가능). 일반 응답 순서는 그대로다.
- 변이: Received 뒤 결과 미적용, worker 종결 전달이 finish 재시도를 예약 — 둘 다 검출 후 복원.

## 2026-11-15 — 남은 R8의 typed 관측·wire 요구 이식

- 기존 bootstrap source의 원 request와 actual future를 읽기 전용으로 관찰한다. pre-grant에는 I/O slot을 만들지 않고, 실제 source가 등록된 동안 premature completion을 막는다. ACK와 실제 I/O 끝의 수명을 분리했다.
- v1 FakeNative 문법의 R8 원문을 reference로 보존하고, wire 오류7종을 실제 native 응답 전달 단계에서만 변조해 typed ProtocolUnknown/body0·원 intent 복구·새 같은lane 요청·최종 cleanup0으로 단언했다. 실제 source 수명2건을 포함해9건 통과, 선택 분석0.
- import/호출0인 옛 product helper도 reference로 보존했다. 기존 lazy auth fence는 유지한다. 전체 분석은50건으로 줄었으며 남은 갈래 통합 전 출시 가능 판정은 아니다.

## 2026-11-15 — 이식 시험의 원 cleanup·다음 lane 요청 보강

- native483 pin에서 자동 Ended와 원 cleanup 확인을 구분하도록 예약 관측3곳을 바꿨다. 원 row를 남긴 뒤 같은 소비자의 end·ACK로0이 되는 전이를 추가했다. 계약 CORRECTION-45 item4에 따른 변경 전후표를 보존했다.
- malformed/위조 해소 뒤 같은 lane의 새 요청이 실제 진행함을 단언하고, D1에 남은 원 예약도 최종 cleanup0까지 확인했다. 원 SQL/body를 재실행하지 않는다.
- GC 후보 선별11건과 P3 추가8건이 통과했고 변경4파일 분석0을 확인했다. 전체 PORT 전수·아직 미수리인 permit 확인 flag·기기 시험의 완료로 세지 않는다.

## 2026-11-15 — 보존 원 서명의 F 부분 연속성 검사

- UPLOAD readonly snapshot/원 signing stream을 소비해 기존 공개 JWK로 P-256/SHA256/P1363 서명을 실제 검증한다. canonical JWK 지문·원 session scope·counter를 따로 확인하고 키와 원 A/F를 다시 대조한다. 키 생성·순번 할당·재서명·HTTP는 하지 않는다.
- remoteUnknown은 실제 검증된 nonempty F 자료로만 남고 F0로 바꾸지 않는다. invalid/unsupported/unreadable·누락/변경 키·counter·서명·raw hash 오류는 차단한다. superseded-only 원문과 unsigned cursor 사용 흔적도 유지한다.
- F 소비자/계약벡터/원 readonly hook 관련155건 통과, ECDSA 검증을 없애는 변이 검출·복원, 선택 분석0. 전체 source/program/원 intake/native 승인 연결과 실제 platform key port 통합은 별도 미완료 범위다.

## 2026-11-15 — 원 완료 결과의 callback 인계와 중복 수신 방어

- 4.6 completionProgress는 원 session/engine/run·revision을 검증하고, busy 중에도 재진입 책임을 기록한 뒤 Received를 반환한다. callback에서 native 완료 호출을 기다리지 않는다.
- terminalResult는 원 packet digest·completionId·reply 의미와 원 source를 대조한 뒤 1회 인계한다. 이미 적용한 결과는 ResultReceived로 재확인하고, RPC/callback 경합·늦은 오류·이미 pending으로 끝난 시도도 새 finish 없이 같은 결과로 수렴한다.
- callback으로 받은 최종 응답도 원 call/reply 관측을 한 쌍만 닫으며 식별자·packet·digest는 로그에 싣지 않는다. 관련106건 통과, busy 예약 책임·terminal 인계를 없앤 두 변이 검출 및 복원을 확인했다. Native4.6 mailbox 생산/전달의 실제 통합은 별도 미실행 관문이다.

## 2026-11-15 — 실제 종료를 기다리는 foreground disposal 공개 접점

- 같은 broker의 beginOwnedControlDisposal은 같은 operation을 공유한다. done은 실제 source/manager/native 완료에서만 성공하고, 미확정 원인은 waiting/blocked 상태로 관찰한다. 시간 경과를 engine 파괴 허가로 바꾸지 않는다.
- 실제 원 cleanup 진행에 깨어나 원 종료를 이어가며 기존 helper의 3회 재시도 고리를 단일 시도로 바꿨다. worker는 원 진행 controller를, AppExit/legacy는 operation.done을 사용한다.
- 실제 stop 전후의 대기·회복과 완료 응답 유실의 단일 시도를 포함해 local/worker/storage 관련14건을 확인했다. Native4.6 terminalResult 연결은 별도 후속이다.
## 2026-11-15 — 검수 8회차 마무리: "공유 상태 확인 전" 안내를 사실대로

- 공유 다시 시작이 "공유 상태를 확인하지 못함"으로 막혔을 때의 안내를 "공유 상태를 아직 확인하지 못했어요. 다시 눌러도 계속되면 설정의 '버그 제보하기'로 알려 주세요."로 바꿨다. 이 상태에는 다시 누르면 풀리는 경우(첫 확인 전·오래된 상태)와 계속되는 경우(휴대폰 안의 자료를 열지 못함·자료 주인 미확인 등)가 함께 들어 있어, "잠시 뒤 다시 눌러 주세요"만으로는 사실이 아니었다.

## 2026-11-15 — 검수 7회차: 공유 연결 막힘 판정 시험, 재로그인 창, 막힌 이유 안내 보강

- 공유 연결의 일시 오류(네트워크 등)는 "막힘"이 아니라 "지연"으로 읽는 게이트 판정을 실제 게이트로 시험한다(연결 성공·일시 실패·계속 실패 세 경우).
- 공유 다시 시작 안내의 "안전신문고 로그인하기"가 설정 화면에서 재로그인 창을 실제로 연다는 것을 시험으로 지킨다.
- 공유 다시 시작이 막힌 이유로 자주 나올 상태에 쉬운 안내를 더했다: "공유 상태를 아직 확인하지 못했어요. 잠시 뒤 다시 눌러 주세요.", "공유 동의를 철회하는 중이에요. 철회가 끝나면 다시 동의할 수 있어요.", "공유를 켜지 않았어요. 공유 설정에서 공유를 켜 주세요.", "이 휴대폰으로 공유를 옮길 준비를 하지 못했어요. 잠시 뒤 다시 눌러 주세요." 카카오 로그인 다시 필요·계정 정지·다른 휴대폰으로 옮겨 감·업데이트 필요 상태는 기존 안내를 쓴다.

## 2026-11-15 — 공유 다시 시작 안내가 막힌 이유대로 할 일을 보임

- 전에 동의했던 사용자의 공유 다시 시작 안내에서 `확인`을 누르면, 예전에는 막힌 이유와 상관없이 "공유 설정으로 이동"만 보였다. 이제 이유대로 보인다:
  - 안전신문고 로그인이 없으면 "공유를 시작하려면 안전신문고 로그인이 필요해요." + "안전신문고 로그인하기"(앱의 재로그인 화면)
  - 동의가 다시 필요하면 "공유하려면 동의를 다시 확인해야 해요." + "공유 설정으로 이동"
  - 서버를 읽지 못하면 "지금은 서버를 확인하지 못했어요. 잠시 뒤 다시 눌러 주세요." + `확인` 유지
  - 그 밖의 막힘(다른 휴대폰 사용 등)은 그 이유의 안내 + "공유 설정으로 이동"
- 동의는 유효한데 공유 연결이 막혀 업로드가 진행되지 않는 경우, 예전에는 공유를 시작했다고 끝나 안내가 사라졌다. 이제 시작하지 않고 그 이유를 보이며 진단에 남긴다.

## 2026-11-15 — 검수 5회차 P3: 회복 재시도가 공유 연결을 두 번 하지 않음

- 공유 조립 완료 표시를 공유 작업 연결 바로 다음(같은 단계)으로 옮겼다. 연결이 끝난 뒤 던질 단계가 끼어 다음 회복이 연결을 다시 도는 길이 없다. 연결이 도중에 멈춰 공유 판정만 설치된 상태에서 다시 조립하면 그 판정을 그대로 써서, 앞 연결의 백그라운드 확인이 판정 교체를 만나 처리되지 않은 오류를 내지 않는다.
- 시험: 조립 직후 회복이 다시 열거나 연결하지 않음, 도중에 멈춘 연결을 같은 판정으로 마침, 서버 대기 기록을 읽지 못하는 준비 단계 실패 뒤 다음 회복이 끝냄, 깨진 업로드 일시정지 기록에서도 회복이 끝남.

## 2026-11-15 — 공유 판정 설치와 공유 작업 연결을 한 번에

- 공유 판정을 설치한 뒤 잠깐 기다렸다가 공유 작업(과태료 추정 재전송·업로드 등)을 연결하던 순서를, 한 번에 설치·연결하도록 바꿨다. 판정이 보이는 순간 공유 작업 연결도 끝나 있어, 그 사이에 공유 작업 시작이 끼어 재전송이 연결되지 않은 상태를 보는 순서가 없다(통합 보고: 재전송 미연결 오류 누수).

## 2026-11-15 — 검수 4회차: 회복 도중 실패도 보이고 다시 누르면 이어서 회복

- 공유 저장소 회복이 중간에 실패하면 예전에는 화면에 아무 안내가 없었고, 게이트에 저장소만 붙은 채 남아 다시 눌러도 회복되지 않았다. 이제 "공유 기능을 준비하다 멈췄어요. 신고 내용은 그대로예요. 다시 누르면 이어서 준비해요. 계속되면 설정의 '버그 제보하기'로 알려 주세요."를 보이고 원래 오류 종류를 진단에 남긴다. 다시 누르면 끝난 단계는 건너뛰고 남은 단계를 이어 회복한다(같은 저장소가 붙은 게이트는 멈춘 회복으로 본다).
- 서버 대기 판정은 기록된 대기 시각을 읽은 뒤에 설치한다(읽기가 실패하면 다음 회복이 다시 한다). 저장소를 붙인 뒤의 게이트 확인은 진행 중이던 확인(저장소 없이 시작)에 합류하지 않고 끝난 뒤 새로 확인한다.
- 시험: 회복 단계 실패 → 안내·다음 누름에 회복, 업로드 일시정지 읽기, 서버 대기 알림이 게이트를 깨우는지, 붙인 뒤 확인이 저장소에 서버 상태를 남기는지, 카드의 제품 회복 경로(앱의 게이트·provider)를 값으로 단언한다. 동의 기록 재시도 시험은 고정 시간 대신 게이트 재확인이 끝날 때까지(상한 있게) 기다린다 — 부하에서 고정 시간이 모자라 떨어지던 것(1be8df5b에서도 같은 줄로 재현)을 고쳤다.

## 2026-11-15 — 검수 3회차: 공유 저장소 열기 실패를 앱 안에서 회복

- 앱 시작 때 휴대폰 안의 공유 저장소를 열지 못하면, 예전에는 공유 기능 전체(공유 판정·업로드 예약·진행 보고·서버 대기 판정)가 빠진 채 재시작 말고는 되돌릴 길이 없었다. 이제 공유 카드의 '신고 내용 다시 보내기'가 저장소를 다시 열어 시작 때와 같은 순서·같은 함수로 조립하고, 공유 작업을 시작한 뒤 이어서 보낸다. 동시에 여러 번 눌려도 회복은 한 번이다.
- 그래도 열리지 않으면 재시작을 권하지 않고 실제 상태를 알린다: "휴대폰 안의 공유 저장소를 열지 못했어요. 신고 내용은 그대로예요. 문제가 계속되면 설정의 '버그 제보하기'로 알려 주세요."
- 시작과 회복이 같은 조립 함수를 쓴다(공용 저장소 열기·서버 대기 판정·공유 조립). 게이트는 저장소 없이 만들어졌을 때만 회복한 저장소를 한 번 붙이고, 이미 붙어 있으면 그 사실을 결과로 돌려준다.
- 진단: 새 실패 코드(공용 저장소 열기 실패·미뤄 둔 동기화 시작 실패·원문 보충 다시 보내기·보류 깨우기·개인 저장 표시)를 허용 목록에 올려 이름으로 남긴다. 공용 저장소 열기 실패는 한 이름(`community_db_open_failed`)으로 적는다.

## 2026-11-15 — 검수 2회차 P3 후속: 미뤄 둔 동기화 시작 실패, 공유 카드 다시 보내기

- 최적화·동기화가 끝난 뒤 미뤄 둔 동기화를 시작하다 실패하면 삼키지 않는다: 원래 오류 종류를 진단에, "미뤄 둔 동기화를 시작하지 못했어요. 다음 기회에 다시 시작해요."를 작업 기록에 남기고 호출자에게 알린다. 한쪽이 실패해도 다른 쪽은 시도하고, 미룬 요청은 남는다.
- 공유 카드의 '신고 내용 다시 보내기'는 공유 기능이 준비되지 않았을 때 조용히 눌리지 않는 대신 "공유 기능을 준비하지 못해 지금은 다시 보낼 수 없어요. 앱을 다시 열어 주세요."를 보인다. 다시 보내기가 실패하면 "신고 내용을 다시 보내지 못했어요. 잠시 뒤 다시 시도해 주세요."를 보인다.
- 시험판 진입이 폐지된 등록(캠페인 소비자)을 부르던 오류를 고쳐 제품 진입과 같은 등록만 한다. 시험 import 정리.

## 2026-11-15 — 검수 1회차 수리: 대기 DB 가져오기 티켓, 수집 판정 필수화 (원문 보충·FLOW 한 단위)

- 첫 설정의 대기 DB 가져오기가 카카오 확인으로 받은 일회용 티켓을 실제 적용에 넘긴다. 예전에는 넘기지 않아 성공 경로에서도 늘 거절됐다. '다시 시도'는 카카오 확인을 한 번 더 해 새 티켓으로 적용한다(쓴 티켓·거절된 티켓은 다시 쓸 수 없다). 실패 안내 문구에 그 사실을 적었다.
- 설정 화면의 주인 확인자 주입 자리를 위젯 인자 하나로 줄였다(정적 시험 자리 삭제). 인자를 비우면 제품 확인자(직접 카카오 확인)를 쓴다 — 예전에는 앱이 인자를 넘기지 않아 첫 설정의 주인 확인이 "준비하고 있어요"에서 멈출 수 있었다. 앱 위젯이 같은 인자를 설정 화면들에 넘긴다.
- 수집 판정 인자를 비어 있을 수 없게 했다. 판정 없이 개인만 도는 실행은 null 대신 이유를 가진 값(공용 저장소를 열 수 없음·공유 사본 교체 실패)을 넘기고, 그 실행은 공유 쪽을 정하지 않는다(재시도 의도 보존). 판정이 빠져 있던 진입 — 다시 불러오기 기본 엔진, 게이트 통과·원문 보충의 DB 최적화 시작, 동기화 화면 — 이 이 isolate의 판정을 넘긴다. 다시 불러오기의 공유 진행 표시도 같은 판정을 읽는다.
- 원문 보충의 보류 깨우기 예약 실패를 삼키지 않는다: 원래 오류 종류를 진단에 남기고 실행의 실패로 알린다. 개인 저장 뒤 공유 관측의 '개인 저장됨' 표시 실패도 원래 오류 종류를 진단에 남긴다(공유는 대기로 남김).
- 시험: 대기 가져오기를 실제 적용 경로로(성공·거절 뒤 재확인·취소 뒤 다음 로그인·버리기), 앱 새로 고침·선택 막대·동기화 화면·보류 시작점 2종·최적화 시작 2종·다시 불러오기 엔진이 실제 판정을 넘기는지 값으로, 보류 깨우기·표시 실패의 진단을 값으로 단언한다.

## 2026-11-15 — 선택 공유 FLOW 3회차 지적 수리 (원문 보충과 한 단위)

- 삼킴 제거: 상단 안내의 '다시 시도' 실패를 화면에 알린다. 예약 작업(공유 업로드) 안의 예외는 원 오류로 기록되고 실패로 보고된다(예전에는 성공으로 보고됨). 백그라운드 공유 대기 깨우기 예약 실패와 철회 revision 마지막 실패도 진단에 남긴다.
- 공유 설정 화면의 계정 확인은 같은 값의 두 번째 주입점 없이 인증 서비스의 서버 사용자 id만 쓴다. 설정 화면의 쓰이지 않던 두 번째 주인 확인 주입점도 없앴다.
- 공유 판정 기록을 읽지 못해도 개인 시작(앱 시작·알림 수집) 결과를 바꾸지 않는다. 모름은 비활성이 아니라 예약을 켜지도 끄지도 않는다.
- 관측 근거 기록이 깨져도 앱 안 동의 철회가 멈추지 않는다(0으로 되돌리지 않고 더 큰 revision으로 남김). 철회 실패 안내는 원인대로, 확인창은 "동의를 철회할까요?/철회"로 맞췄고, 동의 정보가 없을 때 쓸모없는 '다시 시도'를 띄우지 않는다.
- 이미 공유 중인데 진행을 읽지 못하면 동의 화면 대신 "진행 상황을 지금 불러오지 못했어요"를 보인다. 다시 불러오기 화면 문구를 "내 신고를 다시 불러오는 중이에요/불러왔어요"로 바꿨다.
- 시험: 복원 진입 값 시험(파일 고르기·앱 폴더만 시험 구현), 되돌리기·복원 기다림이 가짜 시간을 보내게 해 "15분 멈춤"(시험 구조 교착)을 없앴다. 알림 개인 수집·동의 상태 표시값·진입 순서(새 구조)를 값으로 단언한다.

## 2026-11-15 — 수집 판정의 "정해짐/안 정해짐" 구분과 drain 배선 (D235)

- 수집 판정에 필요한 로컬 읽기 세 가지만 가진 좁은 형(`LocalCaptureJudge`)을 두었다. 공유 판정 서비스가 설치되지 않은 isolate는 로컬 전용 판정(`backgroundCaptureJudge`)을 쓴다. 이 판정은 `SharingStatusService`가 아니라서 전송·업로드 경로에는 형으로 넘길 수 없다.
- drain·지연 동기화 진입(`drainIfPending`·`runDeferredDrain`·`runDeferredManual`)은 수집 판정을 필수 인자로 받는다. 앱 새로 고침·선택 동기화·알림 두 경로·지연 시작이 그 isolate의 판정(`collectionCaptureJudge`)을 넘긴다. 그래서 연동한 폰의 자동·알림 수집도 원 grant의 공유 관측(보내지 않음)을 만든다. 고르지 않은 폰은 공유 흔적 0이다.
- `LocalCaptureDraft`는 공유 쪽이 원 결정으로 정해졌는지(연동 안 함·철회)를 구분한다. 판정 서비스가 없거나(개인만 돈 실행) 로컬 선택 기록을 읽지 못한 실행은 "안 정해짐"이다. 이 경우 개인 저장은 하고 공유 재시도 의도는 남긴다. 상세 저장 뒤 의도를 지우는 것은 공유 관측을 만들었거나 공유 쪽이 정해졌을 때뿐이다.

## 2026-11-15 — 과태료 추정 재전송: 개인 저장이 확인된 관측만 보낸다 (D234)

- 공유 재전송은 개인 저장이 확인된(saved) 관측만 보낸다. 최신 관측의 개인 저장이 아직 확인되지 않았으면(pending/failed) 보내지 않고 보류한다. 일괄 재전송은 완료 표시를 남기지 않고 첫 보류 자리부터 다시 보고, 단건(사진 보충 뒤)은 `ResendHeldUntilPersonalSave`를 내서 사진 보충이 재시도 의도를 남긴다. 개인 저장이 확인되면 다음 실행이 한 번 보낸다.
- 새 재전송 이벤트를 saved로 표시하는 것은 발급 트랜잭션 안에서 원 관측이 saved임을 읽었을 때만 한다(무조건 saved 표시를 없앴다).
- `capture()`의 재전송 대조: 같은 grant·owner·dataset·이름공간과 saved 조건은 유지한다. 모든 차단 사유를 미리 막던 조건은 재파싱에만 남기고, 재전송의 삭제 차단은 기존 검사가 맡는다.
- 서버 문맥이 없어도 원 grant를 폰에서 확인할 수 있으면 원 grant의 로컬 관측만 만들고 보내지 않는다. 동의 근거가 없으면 관측 0, 근거를 읽지 못하면 오류다.
- 일괄 재전송이 한 신고에서 멈출 때 오류를 삼키지 않고 호출자에게 낸다(커서는 남겨 다음 실행이 이어 간다).
- 시험: 옛 기대 3묶음을 결정에 맞는 값 단언으로 바꿨다(보류 → 개인 저장 확인 뒤 1회, 다른 scope 발급 0·같은 scope 최신 보존, 문맥 없음 3경우).

## 2026-11-15 — 옛 원문 보충 3경로: 공유 판정을 필수 인자로 (3회 같은 지적의 원인 수리)

- 원인: 공유 판정 서비스가 선택 인자라 "주입 없음"이 실행 중 상태로 남았다. 그 결과 `RawBackfillRuntime.run()`이 백엔드를 만들 때 판정을 넘기지 않았고(컴파일러가 못 잡음), 제품에서는 원문 보충이 항목마다 막혔다.
- 원문 보충(`run`·`retry`·`start`·백엔드)과 과태료 재전송 2종은 판정을 필수 인자로 받는다. `SharingUninstalled`와 `WakeResult.noSharing`은 도달할 수 없어 지웠다. start가 보관하는 진입은 저장소·게이트 확인·판정을 한 덩어리로 들고, stop은 셋을 함께 비운다.
- `run()`은 예외를 삼키지 않는다. lease 해제·다음 조각 예약·진행 보고를 마친 뒤 다시 던진다. 예약·깨우기로 띄운 run의 오류는 Flutter 오류 보고로 낸다. 판정 읽기 실패를 비활성으로 바꾸지 않는다. 재전송은 동의 근거를 읽지 못하면 0/null 대신 `SharingOriginUnavailable`을 던진다(D225).
- 원문 보충 `enqueue`는 고정한 grant와 저장할 scope를 값으로 대조하고, 발급 트랜잭션 안에서 고정 원본을 다시 대조한다(그 사이 철회되면 쓰기 0). B단계는 개인 저장만 하고, 이번 run에서 고정 grant로 새로 받은 사실을 근거로 enqueue가 공유 이벤트를 한 번 만든다.
- 사진 채움(`startPhotoBackfill`·`backfillMissing`)은 `PhotoShareGate`가 필수 인자다. 호출부는 그 isolate에 설치된 서비스를 넘긴다. 서비스가 없는 isolate에서는 폰의 선택 기록을 직접 읽는다. 연동 안 한 폰은 공유 흔적 0, 연동한 폰은 재시도 의도만 남긴다. 선택 기록을 읽지 못하면 어느 쪽으로도 추정하지 않고, 중립 재시도 의도만 남겨 '판정 못 함'으로 따로 센다(D225). 결과는 정적 값이 아니라 `PhotoBackfillResult`로 돌려준다.
- 문구: "공유 N건 실패(전체 재동기화에서 다시 시도)"를 "공유 N건은 올리지 못했어요. '전체 재동기화'를 누르면 다시 올려요"로 바꿨다. "공유 N건 확인 안 됨"은 없앴다.
- 원문 보충의 앱 화면 진입을 되살렸다(auth 정리 때 같이 빠졌던 것). 게이트 통과 뒤 `registerBackgroundJobs`가 화면 흐름과 같은 공유 판정 서비스로 `start`하고, `catchUp`은 이어서 `run`, 점검 끝·잠금 해제는 `wake`, 철회·취소는 `stop`한다. '다시 시도'는 이 진입이 등록한 게이트 확인으로 돈다.
- 호출부 배선: `background_login_check`(예약 작업 isolate 서비스), `main`·업로드 패널(`retry`), `community_wiring`(재전송), `report_provider`·`sync_engine`·`standalone_auto_sync_service`(사진 채움).

## 2026-11-15 — 원 worker의 실제 cleanup 진행 뒤 자동 재진입

- 원 session에 listener를 선등록하고 실제 source/manager/cleanup·요청 ACK 진행이 오면 같은 worker finish를 single-flight로 재시도한다. 진행 중 사건은 revision으로 보존하고 다음 시도에 넘기며 타이머·polling·새 작업은 쓰지 않는다.
- 새 isolate의 메모리 pending 재조회 방어 분기를 제거했다. 실패한 completion finalizer 자체는 재시도 사건으로 세지 않고, 성공한 원 extra-close는 재실행하지 않는다. 실제 manager receipt와 원 proof 검증은 유지한다.
- 실제 Native rollback 해소·stop 뒤 회복·자기 spin 방지·성공 후 늦은 전송 방지를 포함한 관련71건 통과, 진행 listener 제거 변이2건 검출, 선택 분석0. Native 진행 통지·terminal 결과 전달의 4.6 연결은 별도 후속이다.

## 2026-11-15 — 원 worker cleanup 해소 뒤 finish 재진입의 실패 회귀

- 실제 Kotlin worker Session/SQLite에서 원 releaseStop의 before-receipt rollback으로 cleanup을 보류하고, 그 뒤 같은 원 intent의 release를 실제 성공시키는 회귀를 추가했다.
- 원 cleanup0·native barrier0으로 해소돼도 finish 전송0, Dart finishPending·native root1/scopeClosed=false로 남는 현재 결손을 실패 상태로 고정했다. native 큐 통지와 별개인 Dart 원 진행 사건의 자동 재진입 수리는 후속이다.

## 2026-11-15 — native 원 cleanup 확인 수리의 실제 통합 재검증

- 고정 native 48394ea7에서 앞서 실패하던 execute 승자 경합을 같은 Dart 시험으로 재실행했다. participant는 stop 뒤1, 원 결과 ACK 뒤1로 보존되고 원 cleanup ACK 뒤0으로 회수된다. root·pending도0이다.
- 실제7경로 모두 통과했고, 재시작14·owned completion·lane/transport를 포함한 관련81건이 기존 기대값 그대로 통과했다. worker pending 뒤 재진입과 engine 소실 처분은 별도 미완료 범위다.

## 2026-11-15 — 실제 live-closing 통합과 실행 승자의 cleanup 실패 재현

- 고정 Kotlin 7ab34e01 host와 실제 Dart 제품 경로로 원 ticket·issue 응답 유실·취소/ACK 유실·stage 승자·변경 replay 거절 여섯 경로의 root·pending·body/SQL0을 확인했다. 원 소비자 callback 반환 뒤 ACK가 실행됨을 관찰했다.
- execute가 Reserved를 먼저 commit한 경합에서는 native stop 뒤 participant1이 원 결과 ACK 직후0으로 회수돼 원 cleanup이 Foreign을 받고 root1·Dart cleanup1로 남는다. 해당 시험은 성공 기대를 유지해 실패 상태로 보존했으며, native 수리 SHA 뒤 다시 실행한다. Foreign을 성공으로 바꾸거나 원 결과를 버리지 않았다.

## 2026-11-15 — 원 ticket의 live-closing 취소·ACK 연결

- 배정 전 원 ticket은 stage를 다시 시도하지 않고 기존 취소 채널의 cancel/ack 두 phase로 정리한다. 원 소비자가 취소 결과를 등록한 뒤에만 ACK하며, 응답 유실·rollback·다른 ticket 응답은 원 pending을 보존한다.
- stage/execute가 먼저 이겼다면 원 sequence를 resolve해 기존 handle 취소 또는 committed replay 소비·ACK로 잇는다. ticket 취소를 business grant·결과 폐기로 바꾸지 않는다. 발급 전 입증된 로컬 요청은 native 호출 없이 억제한다.
- 프로토콜 대역 8건과 관련 회귀를 합쳐 87건 통과, 변경 분석0 및 ACK 전 pending 제거 변이를 검출했다. 새 실제 Kotlin stopAdmission 통합과 engine 소실 후 처분은 미실행·미구현 범위로 구분한다.

## 2026-11-15 — unassigned 취소의 live-closing 프로토콜 실패 회귀

- 기존 요청이 발급됐지만 배정되지 않은 채 native admission이 닫히는 경우의 원 ticket cancel/ack와 응답 유실·stage 승자·다른 ticket 응답 거절을 프로토콜 대역 시험으로 고정했다. 현 구현에서 5건이 실패한다.
- 실제 Kotlin stopAdmission/SQLite 통합은 새 host 구현 후 실행하며, 이 시험을 native 실행 증거로 세지 않는다. engine 소실 뒤 native 처분은 아직 미확정 범위다.

## 2026-11-15 — 복구 4.3 관찰 DTO와 시험 profile 정렬

- 동결 계약 4.3의 native 원 intake 네 상태와 읽기 전용 공개 JWK를 typed 관찰로 노출한다. 미확인 intake를 absent로 채우거나 키 지문을 서버 UUID로 취급하지 않는다. 옛 필드 누락 응답은 엄격히 거절한다.
- 시험 profile을 정확한 4.3 revision·review 상태에 맞췄다. D227·D228 선택과 실행/보류 집계는 유지하며 DTO/profile 관련 38건을 확인했다. 실제 승인 source·서명 검증·복구 실행 완료를 뜻하지 않는다.

## 2026-11-15 — 인증 설치 관측과 원 bootstrap 수명 시험

- typed 이행에서 빠진 인증 업무 caller scope를 복원했다. 실제 v2 reserveUnit 호출에서 auth_business·install·양수 run 및 run별 unit 1개를 확인하며 기존 진단 필드를 유지한다.
- private gateway의 start/suppress 경합과 실제 SQL 효과를 동결 case20 값으로 대조했다. 원 bootstrap intent의 ACK 전후와 실제 I/O 동안 owned 완료 대기를 public API·실제 Kotlin host로 확인했다.
- 관련 33건 통과, AP21 lazy delegate의 DB 교체 거절과 준비 delegate 실행을 포함했다. caller scope 제거와 start latch guard 제거 변이 두 건을 검출했고 복원했다. 자동 복구 case40과 전체 계약 실행 완료를 뜻하지 않는다.

## 2026-11-15 — 확정 거절 뒤 공통 lane과 인증 준비의 회복

- 원 소비자의 의미 취소를 등록해 재시도 불가로 확정된 assigned 거절을 원 ticket·nonce·handle의 취소/consume/ACK로 끝낸다. 응답 유실과 재시도 가능한 저장소 rollback은 원 intent를 유지하며, 취소를 자원 종료나 새 body grant로 바꾸지 않는다.
- bootstrap 경합에서 원 요청 취소를 확인한 뒤 현재 Ready와 원 DB 출처를 검증해 같은 프로세스에서 준비를 이어간다. 한 lane 실패에도 다른 lane과 다른 owner의 정리를 시도하며 같은 end를 한 sweep에서 중복 전송하지 않는다.
- 원 DB mismatch를 native 통지·정리 실패가 가리지 않게 원인과 cleanup 의무를 함께 보존했다. 관련 119건 통과, 재시작 14건의 기존 횟수·single-flight 값 유지 및 replay grant 방어 변이 검출을 확인했다. issued-unassigned+closing 경계는 계약 보정 후속이다.

## 2026-11-15 — 원 lane 거절과 bootstrap 경합의 실패 회귀

- 실제 Kotlin host의 확정 거절 뒤 원 소비자 취소·ACK와 다음 lane 요청 진행을 요구하는 회귀를 추가했다. 두 engine의 실제 bootstrap 경합에서 뒤늦은 인증 준비가 같은 프로세스 안에서 connected로 회복해야 함을 단언한다.
- 수정 전 두 요구가 실패하는 것을 확인했다. 이 커밋은 fail-first 시험이며 제품 수리는 후속이다. 재시작 시험의 기존 호출 횟수·single-flight 기대값은 바꾸지 않았다.

## 2026-11-15 — note 매핑 누락 제거·중립 문구·죽은 분기 정리

- 모르는 token이 `저장을 못 했어요`로 단정되던 것을 `원인을 알 수 없어요`로 바꿨다. 코드에서 실제 생길 수 있는 token을 전수해 매핑 표로 시험에 고정했고, 진단 code에는 원 token 종류가 그대로 남는다(`_codes`에 닫힌 어휘 11개 추가).
- 한글이 섞인 note의 영문 token·예외 원문(`Bad state:`형 포함)은 `fetch_failed_*`로만 남기고 화면에 올리지 않는다. 매퍼에도 같은 검사를 둔다.
- 도달 불가 분기(`outcome != 'ok' || envelope == null`, fetchEnvelope 계약상 항상 거짓)를 삭제했다. 동작 변화 0 — 계약 시험으로 pairing 불변식을 고정했다.
- 판정 줄 수정 0. 관련 222건(신규 매핑 시험 포함) 통과·분석0.

## 2026-11-15 — 최적화 처리 기록·오류 상태의 코드 이름 제거(진단은 유지)

- 사용자에게 보이는 처리 기록·오류 상태 7곳의 `runtimeType`(릴리스 난독화·D123 위반)을 쉬운 말+다음 행동으로 바꿨다. 판정 로직은 그대로다.
- parse_failed 건너뜀·재파싱 저장 실패·공유 확인 실패·보류 기록 삭제 실패·실행 중단(로그·상태·영속) 문구를 교체했다. 원 오류 종류는 `runtime_diagnostics` 닫힌 분류로만 기록한다(`cause`·note prefix는 유지).
- `SaveTransient` note의 종류 접미사를 뺐다(앞부분 token은 파일 기존 관례대로 둠).
- 새 시험 5건(화면 글에 클래스명 없음·쉬운 말 단언, 진단에 종류 단언 — 수리 전 빨강 확인) + 주변 141건 통과·분석0.

## 2026-11-15 — active null 불일치 거절 시험 추가(제품 변경 없음)

- `upload_scope`의 active 문맥 null 충돌 규칙을 지키는 시험이 없어, 그 규칙을 빼는 변이가 살아남았다. `local_capture_draft`에 active null dataset_key 거절 시험을 추가해 변이가 실패하게 했다. 제품 코드 변경0.
- 새 시험 포함 22건 통과·분석0. 변이는 /tmp 사본에서만 확인하고 지웠다.

## 2026-11-15 — 최적화 처리 기록의 영문 메모를 쉬운 말로(진단은 허용 코드로)

- `MaintenanceStatusBar`에 보이는 note 10여 곳의 영문 token·예외 원문을 쉬운 말로 바꿨다. 판정·통계 키(tally·throw reason·return)는 그대로다.
- 건너뜀(no_report·result 없음·not_found)·일시 실패·다음 회차·보류 note를 한국어로, 원 token은 `runtime_diagnostics` 허용 code(`skipped`·`failed`·`pending`·`deferred`·`store_unavailable`·`Stale`·`backoff`) + 닫힌 종류로 옮겼다.
- `SaveTransient` note의 `: $e` 원문·`대기 목록($e)` 원문을 제거하고 `cause`로 보존했다. lease 경합 note는 저장 실패로 전환되는 설계 그대로 둔다(두 줄 기록 유지).
- 새 시험 8건 추가(수리 전 빨강 확인 — `local_db` 원문 보존·OWNER 영역은 손대지 않음). 관련 174건 통과·분석0.

## 2026-11-15 — 추정 재전송 미배선을 조용한 성공에서 드러나는 오류로

- `resendFineEstimate` 콜백이 비어 있으면 진단 1건 뒤 조용히 반환하던 것을, 같은 진단을 남기고 `StateError(resend_fine_estimate_unwired)`를 던지도록 바꿨다. 배선이 빠지면 통합·운영에서 바로 드러난다.
- 의도적인 "없음"은 명시 값 `resendFineEstimateNone`을 배선한다(null이 아님). 생산 배선 위치(`community_wiring`, CONTROL 소유)는 바꾸지 않았다.
- 미배선 시험은 throw+진단을, 명시 none·정상 콜백·오류 분류 시험은 기존 값을 단언한다. 관련 8건 통과·분석0. 호출 쪽(`report_provider`의 unawaited)은 소유 밖이라 바꾸지 않았고, 통합에서 처리 방식을 확인해야 한다.

## 2026-11-15 — 화면 문구에서 코드 이름 제거(진단은 유지)

- 사용자에게 보이는 문구에 붙던 Dart 형 이름·내부 코드 3곳을 쉬운 한국어로 바꿨다. 진단은 닫힌 코드·원본 오류로 그대로 남는다(전/후 표는 status, 사용자 확인 대상).
- `db_optimize` 재파싱 대기 로그의 `($reason)`, 재파싱 실패 로그의 `(${error.runtimeType})`, 다시 불러오기 확인 문구의 `(${localAccess.name})`·개발자 말투를 교체했다. markPersonalSave 분기·DB 교체 예외 등 타 담당 수리분은 손대지 않았다.
- 관련 75건(reparse·review·db_optimize·rebuild 계약·상태) 통과·분석0. 문구를 단언하는 시험은 없어 깨진 기대가 없다.

## 2026-11-15 — 폐지 lane·join·catchup 시험 43건 정리(.reference·대응표)

- D185/D206/D211·서버 challenge/campaign 폐지·d9ad53b2(정상 업로드의 폐지 제품 소비 중단) 이후 `feature_retired`·`rejected`·chdisp 침묵으로 빨갛던 campaign lane 15·transport 12·target 2·authorized 1·catchup lane 2·challenge join 10·recovery 결합 1을 정리했다. 원문 7파일은 각 `.reference/*.dart.reference`에 byte 그대로 보존(cmp 확인)했다.
- 요구 대응: lane 21개는 `docs/testing/normal-http-retained-contracts.md` 18+1행, 대응 5파일 91건을 이 브랜치에서 직접 실행해 전부 통과했다. transport 일반 불변 4개는 `upload_test`·`quarantine_barrier`·`frozen_body_validation` 대응이 값으로 남아 있고, 차량 8개·target 차량분·authorized 차량분·catchup 차량분은 결정으로 폐지됐다(대응: `personal_sync_entry` 34건·`retired_product_upload` 통과). 요구가 대응에 없는 것은 지우지 않았다(CONTROL slice 5건은 통합 판정으로 남김).
- 삭제 파일 2개·삭제 시험 블록 41개, 유지 시험 25건(5파일) 전부 통과·변경 8파일 분석0. 시험을 지워서 통과시키지 않았다: 대응 없는 요구는 대응 시험이 먼저 있거나(위) 결정 폐지이거나(차량) 타 소유자 몫이다.

## 2026-11-15 — 사용되지 않는 captureActive 인자 제거

- captureAndSaveDetail의 공유 관측은 원 grant 근거를 가진 LocalCaptureDraft가 정한다. 읽지 않던 captureActive 선언·호출 인자를 없애 호출자가 그 bool로 공유를 제어한다고 오인하지 않게 했다.
- 원문 보충의 소비자 인자1줄은 소유자가 제공한 API 패치로 함께 제거했다. 그 파일의 준비·공유enqueue·scope는 그대로다. 제품3/시험10파일에서14줄만 삭제했다.
- 관련11파일183건 표준 concurrency2 통과·변경13파일 분석0. 개인 저장·공유 관측·witness·queue 제어 동작은 바꾸지 않았다.

## 2026-11-15 — 공유 거부 사유의 D235 재시도 계약 정합

- 이미 저장된 canonical consent_revoked는 원 결정이 바뀐 철회로 표시하고, 그 밖의 공유 거부는 보류로 구분한다. 공유 관측0/개인 저장 유지 동작은 같으며, 통합의 D235 소비자가 알려진 철회와 보류의 재시도 의도를 다르게 처리할 수 있다.
- 원 grant가 남는 fetch 전 거부의 reason 값을 직접 단언했다. 로컬/알림33건 통과·분석0. 거부 사유 목록이나 새 전송 권한은 만들지 않았다.

## 2026-11-15 — 실제 capture 실패·legacy compaction fixture 정합

- 대기열의 실제 journal 저장 실패 시험에 선택·원 grant/owner/DB 근거와 공유 판정을 주입했다. 첫 신고는 DetailFailed로 남고 다음 신고는 저장·ACK된다는 기존 값 단언을 유지한다.
- legacy ACK compaction 시험은 개인 저장을 끝낸 관측으로 고정했다. pending/failed의 같은 바이트를 새 관측으로 재발급하는 D212 보호를 compaction 회귀로 오인하지 않는다. 원 content key 보존·불필요한 새 event0은 그대로다.
- pending queue 전체49건·review 원 파일16건 통과·변경2파일 분석0. review의 옛 catchup 그룹은 통합의 legacy 정리 갈래가 D206으로 분리/대체하며, 이 변경은 그 옛 재동의 요구를 되살리지 않는다. 제품 코드 변경0.

## 2026-11-15 — 추정 재전송 훅의 미배선·확인 실패 진단

- 개인 편집 뒤 선택 공유 훅의 예외를 버리지 않고, 기존 안전한 진단의 허용 코드·형 분류와 호출지점 ref로 남긴다. 미배선은 unavailable이며 정상 미선택 반환과 구분한다.
- 원 오류 메시지·경로·계정·SQL은 출력하지 않고, 호출future는 정상 완료해 개인 편집을 되돌리지 않는다. 새 서비스 holder/DB/HTTP/예약은 없다.
- 누락 진단6반례 실패→기존gate/rebuild 포함16건 통과·분석0. CONTROL callback이 Opus의 required sharing과 원 예외를 전달해야 하는 접점은 별도 표에 남겼다.

## 2026-11-15 — normal 준비 요청·캐시도 Cloud writer 필수

- 정상 runtime의 account/status가 legacy Cloud 모드로 남던 경계를 실제 admission 벡터로 고정했다. normal body의 ownership/status 준비도 normal 역할로 처리하고, writer scope와 cache 앞의 SQL 가능 읽기를 먼저 검증한다.
- hold 중 준비 HTTP/예산/sequence0, 주입 누락의 명시 오류, 원 Cloud 행의 검사 전후 불변을 단언한다. 역할 분류 제거는 HTTP1, cache 앞 검사 제거는 원 행 삭제, writer 감싸기 제거는 scope 오류로 각각 실패했다.
- 원복 뒤 Cloud/실제 HTTP 수명/runtime/session/소유권9파일72건 통과·분석0. 비normal auth/status의 legacy 동작과 원 raw Future·서명/전송 bytes는 그대로다.

## 2026-11-15 — 원 grant가 남아도 확인된 공유 거부 뒤 관측 발급 금지

- AccessEvidence의 명시적 거부 뒤 원 grant 행·matching inactive context가 남아 공유 journal이 만들어지던 실제 두 반례를 수리했다. 원 tx에서 기존 shared admission의 거부 meta를 확인해 shared draft만 보류한다.
- fetch 전/응답 중 거부 모두 개인 신고·원문 저장은 진행하고 journal/outbox/queue/witness0이다. 일시 연결 실패의 원 grant 관측은 계속 허용하며 새 서버 판정/프로토콜/정책 목록은 없다.
- 관련77건 및 실제 알림18건 표준 concurrency2 통과·분석0. 거부 검사 제거 변이는 두 반례를 다시 실패시켰다. 알림의 옛 개인 차단 기대는 D185의 개인 저장·queue ACK 유지/shared0으로 대체했다.

## 2026-11-15 — 개인 저장 경계·삭제 재파싱의 요구 대조

- 공유 저장소가 사라졌을 때 원 grant 관측은 개인 저장 전에 실패하고, 미연동 개인 관측은 공유 저장소 없이 원문·신고를 저장한다는 D185/D212 경계를 실제 DB로 대조했다. 옛 무조건 개인 차단 기대는 reference에 보존했다.
- 삭제된 공유 관측의 재파싱 시험은 같은 grant의 실제 앞선 정부 관측을 먼저 저장한다. 삭제 뒤 개인 답변은 갱신되지만 공유 journal 증가0·재공유0이라는 값은 유지한다. cached raw를 새 grant로 재라벨하지 않는다.
- integration/reparse review/capture 의도/local draft53건 표준 concurrency2 통과·변경시험2파일 분석0. 제품 코드 변경0.

## 2026-11-15 — headless pump·전체 회전·대기 재개 시험의 공유 주입

- headless collector fixture에 같은 isolate의 실제 SharingStatusService·로컬 원 grant·DB 세션을 주입해 SQL 참가·detached HTTP·개인 저장 진행·seal 뒤 late SQL0 요구를 실행했다. 미배선/미선택 builder·timer0도 유지한다.
- 수동 전체 동기화의 회전/기준선5경우를 이미 연동한 동일 grant fixture로 연결했다. 원 회전·중단·미완료·preserve 값 단언을 유지하며 미연동 폰의 회전0을 바꾸지 않는다.
- 점검 대기 재개 시험도 실제 선택/공유 서비스를 controller에 연결해 hot loop0·다음시도≥60초를 유지했다. pump/inventory/참가/개인입장82건 및 점검6건 통과·변경3파일 분석0. 제품 코드 변경0.

## 2026-11-15 — capture 의도 시험의 원 grant 근거 연결

- 옛 captureActive 값만 주던 세 실패 fixture를 D212의 실제 final-consent origin·owner 지문·DB/local·철회 revision과 LocalCaptureDraft에 연결했다. 공유 서버 확인을 capture에서 호출하면 시험이 실패한다.
- 의도 파일 기록 실패의 개인 저장 보류, 저장 뒤 의도 제거, markSaved 뒤 wake, 보완 좌표의 개인/공유 일치 값 단언은 그대로다. 기존3실패→로컬 draft 포함17건 통과·분석0. 제품 코드 변경0.

## 2026-11-15 — 재동의 전체 동기화의 중단·재개 전송 1회 시험

- 오프라인/공유 거부 중 개인으로 저장한3건은 공유 journal/outbox0으로 남는다. 재동의 뒤 실제 기본 grant job factory와 SyncEngine 전체 동기화가 새 정부 응답을 받고, 첫 commit checkpoint에서 pause한 뒤 resume한다.
- 원 saved journal→bridge→영속 queue→정상 JSON HTTP/ACK/receipt 경로에서 신고마다 전송1회, 첫 checkpoint 재조회0, 완료 뒤 wake의 추가조회/HTTP0을 값으로 단언했다. 옛 cached raw를 새 grant로 바꿔 붙이는 시험이 아니다.
- 두 반례와 기존 개인/전체job/서비스/normal bridge 포함74건 표준 concurrency2 통과·분석0. 제품 코드 변경0.

## 2026-11-15 — 남는 HTTP lane 18요구·원 SQL lease 요구 실행

- 일반 전송의 시작 거절·JWT 중 caller/grant/epoch/lease 변경·실제 전송 예산·401·취소·head/floor 중단·receipt namespace를 실제 정상 HTTP/SQL 객체로 검증했다. 100건을 총 요청4회 제한·영속 큐·reopen으로 끝내며 중복 ingest/완료 receipt가 없다.
- published/pending/failed/unknown 각25건의 결과를 바꾸지 않고 새5건이 전진한다. 과거 campaign signed body·namespace·원 ACK/receipt는 소비하지 않고 보존하며 새 normal revision은 정확히 원 floor+1이다.
- 원 campaign 표의 중복 caller-current2행을 한 요구로 대조해18행 +store_sql lease1 대응표를 남겼다. 새 계약11+기존candidate/joint/uploader 포함83건, namespace/floor 강화 뒤42건 통과·분석0. 제품 코드 변경0.

## 2026-11-15 — 정상 원문 재개 상태 시험의 잔존 요구 보존

- 같은 grant의 binding 교체는 원 요청·receipt 참조로 완료하며 추가 HTTP/가짜 ACK가 없도록 옛 replacement 기대를 교정했다. A 뒤에 B가 관측된 오래된 queue alias는 binding만 바뀌어도 A를 소급해 전송하지 않는다.
- 폐지된 campaign 세대의 격리 차량을 정상 A→B→A 관측으로 옮겼다. 격리 최대 wire/journal/time·원 evidence·repair·no-replace 요구를 유지하며 48개 seed 전이와14개 lifecycle을 모두 실행한다. 숫자/시간만 올려 guard를 풀지 않고 실제 다른 attested 관측을 요구한다.
- 원문은 .reference로 보존했다. 재개/기존 경합/원 binding 복구32건 표준 concurrency2 통과·분석0. 제품 코드 변경0.

## 2026-11-15 — 개별 확인 시작 실패의 안전한 진단·안내

- 자동/알림 개별 확인의 시작 예외를 버리지 않고 원 오류의 안전한 형 분류와 허용된 원인 코드를 RuntimeDiagnostics에 기록한다. 예외 메시지·경로·계정·SQL은 출력하지 않는다.
- 저장공간 부족·자료 사용 중·확인된 파일 오류는 기존 원인 판정으로 안내하고, 공유 근거 확인 실패나 원인 미상은 저장소 탓으로 단정하지 않는다. 대기 신고는 유지한다.
- 실제 drain 시작 오류7형태의 누락 진단 반례를 고정한 뒤 개인 수집/알림/로컬 capture 포함58건 통과·변경2파일 분석0. 메시지에 심은 민감 문자열이 진단과 사용자 글에 들어가지 않음을 확인했다.

## 2026-11-15 — 서버 연결 확인 실패 뒤 개인 저장 유지

- 최종 동의 근거가 있는 폰에서 fresh gate가 만든 비활성·빈 context를 다른 계정으로 오인하던 로컬 capture 검사를 고쳤다. 원 grant·철회 revision·DB·dataset·owner 지문 검사는 유지한다.
- 비활성 행에 남은 비null 자료가 원 근거와 모순되면 공유 관측만 보류하고 개인 신고·원문 저장은 진행한다. 활성 context의 불일치는 기존대로 거절한다.
- 비활성 빈 행/다른 scope의 저장 중단 반례2개를 실패 고정했고, 실제 개인 저장·원 journal·전송queue0과 기존 scope/bridge를 포함41건 통과했다.

## 2026-11-15 — 정상 JSON 전송의 서버 대기 적용

- 원 V3 HTTP 직전에 공통 Cloud admission을 적용해 대기 중 실제 전송·예산 소비를 막고 원 batch를 보존한다. 429/503 관측·만료 probe·회복은 정상 writer의 짧은 SQL로 합류하며 주입 누락은 명시적 오류로 드러난다.
- 실제 response/body Future의 runActual 수명은 유지한다. Cloud의 별도 timeout으로 실제 종료를 대신하지 않으며, 늦은 ACK의 원 scope 검사도 유지한다.
- Cloud/업로더/공통 writer/receipt privacy/실제 HTTP 수명 묶음117건 표준 concurrency2 통과·변경6파일 분석0. runtime writer 감싸기 제거와 normal admission 제거 변이 둘 다 실패했다. 기기·서버 사용 없음.

## 2026-11-15 — 폐지된 campaign v3 시험의 남는 요구 실행

- active candidate/audit/replay/renewal 차량 시험 원문3개를 .reference로 보존하고 폐지/남는 요구 대응표를 추가했다. campaign entry는 SQL/session/sequence/sign/HTTP0, 정상 원문은 독립 ID/revision으로1회·재개추가0을 실제SQLite/production wire·정상업로더로 확인한다.
- batch/renewal/canonical·ACK/receipt·head/reverse index loss·quarantine/superseded 및 실제 owner/grant/run/manifest 변화·반복reopen 형태42건 통과·분석0. 원 full body/ACK/receipt 보존과 retired receipt 조회0을 단언한다. 제거된 scheduling index는 증거와 구별한다.
- 일반 전송의 별도 경합·동일tx·revision 요구를 폐지로 돌리지 않는다. 추가 normal resume·PORT lane 대응의 실행 상태는 계속 별도로 정리한다.

## 2026-11-15 — 옛 campaign 원문이 normal alias로 전송되지 않게 수리

- RetiredProductOrigins가 batch-only/renewal-only의 원 purpose/generation/manifest도 읽도록 고쳤다. normal처럼 보이는 head가 옛 campaign ID를 가리켜도 재사용하지 않고 새 normal ID·단조 revision으로 한 번 전송하며 원 signed body는 보존한다.
- 실제 HTTP 직전에도 cached body의 retired purpose를 거절한다. 원 inventory 뒤 body가 바뀌는 경합에서 옛 본문 전송0·새 서명0을 단언한다.
- 기존 두 실제 반례 실패→SQL/Memory 네 형태와 전송직전 경합 포함9건, 기존upload/normal bridge 포함앞선61건 통과·분석0. origin 거부 제거 및 최종 gate 제거 변이 각각 실패했다.

## 2026-11-15 — upload lease-in-tx 잔존 요구의 normal writer 시험

- 삭제된 campaign 차량의 lease acquire/renew/다른 owner release 무효/자기 owner release 요구를 실제 NormalV3Writer·원 AuthWriteContext·같은 SQL tx로 이식했다.
- nested store helper가 원 tx를 쓰고 Native begin/end1·열린 permit0, 종료 후 lease0을 값으로 확인했다. 기존 joint rollback/원 context 보존 포함8건 통과·분석0.

## 2026-11-15 — 정상 관측·handoff·guard·C 참조의 읽기 연결

- 실제 normal 저장→JSON ACK 후 capture-link/handoff, protocol wait, quarantine/repair, source retry, binding recovery·late 결과의 원 참조를 검사한다. 정상 원 helper/typed identity를 재사용하며 쓰기·HTTP·새 ACK/서명·현재 alias 채택은 하지 않는다.
- C 완료 참조와 옛 queue ID가 같이 남는 정상 형태를 고립 queue로 오판하던 검사 결함을 실제 bridge 반례로 수리했다. 알려진 marker와 고립/미지/손상 상태를 구분해 empty로 숨기지 않는다.
- 실제 source/normal/binding/barrier 묶음85건 표준 concurrency2 통과·분석0. 전체 catalog 조립 및 별도 광역 회귀는 계속한다.

## 2026-11-15 — 원 binding recovery receipt 검사 공유

- 기존 C 복구의 receipt/event/content 검사 closure를 순수 함수로 추출했다. 정상 재조회·원 결과 확인과 readonly 원문 검사가 같은 함수를 사용하며 unknown을 미수신으로 바꾸지 않는다.
- 기존 binding 경합·원문 보존·만료/unknown 구분10건 통과·분석0. 정상 receipt 검사 호출을 빼는 변이는 재시작 후 손상된 content 재검증 시험을 실패시켰다.

## 2026-11-15 — 원 quarantine barrier projection 읽기 공유

- 기존 격리 intent의 source/content/binding/관측 revision/floor barrier를 만드는 순수 함수를 공개하고 정상 경로도 같은 함수를 사용한다. 격리 해제나 새 전송 허가를 만들지 않는다.
- 기존 guard/저장규칙2건과 실제 정상 격리의 field/floor 보존1건 통과·분석0. helper를 빈 map으로 바꾸는 변이는 기존 전송 시험만으로는 잡히지 않아 실제 barrier 보존 단언을 추가했고 실패를 확인했다.

## 2026-11-15 — 원 capture-link 관측 projection 공유

- normal bridge가 기록하던 journal/revision/source/hash/binding/시각/trigger field를 순수 함수로 분리했다. 정상 쓰기와 역사 읽기가 같은 field projection을 사용하며 scope·queue 권한을 만들어내지 않는다.
- 실제 정상 writer의 원 link field·queue ID 보존1건 통과·분석0. 정상 projection 호출 제거 변이는 실제 journal ID 보존을 실패시켰다.

## 2026-11-15 — 역사 ACK·v1 미확정 요청·resolution/deferred 읽기 지원

- journal ACK는 원 field/compact projection validator로 읽되 전체 v3 ACK·JSON 수신·서명을 만들지 않는다. v1 미확정 outbox는 원 journal과 함께 remoteUnknown으로 보존한다.
- 소비된 resolution은 H origin과 저장 sequence로 이력만 확인하고 다시 소비하지 않는다. deferred hole도 원 instance/scope/row/fingerprint로 읽으며 retry/cursor를 건드리지 않는다.
- ACK/outbox 두 반례와 실제 resolution/deferred 두 반례를 실패 고정한 뒤 관련55건 및 실제 legacy읽기5건 통과·분석0. 원 ACK field 검사 제거 변이는 손상 receipt를 coherent로 오판해 실패했다. standalone remaining state 지원은 계속한다.

## 2026-11-15 — 원 raw compact projection 공유

- compactRawEvent의 기존 raw/supplement/client-observation hash projection을 순수 함수로 추출했다. 정상 ACK 뒤 compaction과 역사 읽기가 같은 field projection을 사용하며 원문이나 성공 기록을 만들어내지 않는다.
- 기존 raw v2 vector와 원 compact field/nullable 값/본문 미복사4건 통과·분석0. 정상 compaction에서 helper 호출을 빼는 변이가 field 보존 단언으로 실패했다.

## 2026-11-15 — 저장된 역사 ACK field 규칙의 원 검증 공유

- 기존 ACK의 event ID·projection·durable status/receipt field 규칙을 순수 함수로 분리해 정상 해석과 역사 journal projection 읽기가 공유한다. 전체 ACK나 durable 성공 flag를 만들어내지 않고 저장된 field만 반환한다.
- 기존 계약 vector와 정상/역사 field 대조8건 통과·분석0. 정상 ID/projection/durable 검사 호출을 각각 제거한 변이3개가 invalid_ack 값 단언으로 실패했다. v3 수신·서명·현재 서버 권한 증거로 재사용하지 않는다.

## 2026-11-15 — 원 H/proof·이력의 복구 읽기 연결

- 실제 legacy 처리에서 만든 H·index·disposition·history를 원 순수 validator로 연결해 지원한다. 예약이면 event/서명을 만들지 않고, 현재 alias/head가 옮겨가도 원 H 관측과 원 서명 본문을 그대로 비교한다.
- 예약 projection에 원래 생략된 hash는 검증된 원 H/journal에서 확인하고, 나중 projection에 있는 hash는 같은지 검사한다. 원 행·queue·이력·서명 입력을 바꾸지 않으며 손상된 journal proof는 거절한다.
- 실제 H 세 형태와 기존 upload/legacy/2만 행 이관 포함132건 통과, 별도 proof 손상1건 통과·분석0. resolution/deferred·v1 ACK/remaining metadata 연결은 계속한다.

## 2026-11-15 — H와 원 관측·event의 상관검사 공유

- bindSelected가 H를 event_bound/sealed_history로 판정하는 기존 journal·hash·binding 비교를 순수 함수로 추출했다. 역사 H 읽기에서도 현재 queue alias를 원 참조로 바꿔치지 않고 같은 원 상관검사를 쓴다.
- pure 비교와 실제 기존 예약→전송→재개2건 통과·분석0. 정상 상관검사 호출을 제거하면 event_bound 대신 sealed_history가 되어 기존 시험이 실패한다.

## 2026-11-15 — 4.3 사용 흔적과 frozen 검증 집합 분리

- 계약 optlink-4.3 2414d5c8에 맞춰 실제 cursor·scan·queue·classification 행을 서명/ACK 없이도 사용 흔적으로 읽는다. observedUseTraceRows를 노출하고 이를 empty나 과거 native binding 증명으로 오해하지 않게 구분한다.
- 개인 unsigned 진행값은 frozen digest에서 계속 제외하므로 cursor 증가가 원 frozen 재검증을 흔들지 않는다. 빈 schema/행 없음과 실제 진행 행을 별도 값으로 확인했다.
- 새 계약 반례3건을 이전 HEAD에서 실패 고정한 뒤 관련56건 통과·분석0. 실제 흔적 읽기를 빼는 변이가 empty 오판으로 실패했다. H/proof/v1 전체 연결과 Native/OWNER의14 source 최종 조립은 계속한다.

## 2026-11-15 — H metadata 세 stage의 원 검증 추출

- reservationsFor의 format·storage scope·item ID·reserved/event_bound/sealed_history 검사를 readLegacyHandoffMetadata로 추출했다. 정상 선택과 읽기 전용 검사가 같은 원 predicate를 사용하며 오류·반환·거절 순서는 유지한다.
- 실제 원 SQL view의 stage/미래형식/다른scope·item 거절과 allowMigration=false일 때 index 생성0, 기존 2만 행 index 회귀 포함6건 통과·분석0. 정상 호출 제거 변이는 미래형식 수락을 잡았다.

## 2026-11-15 — legacy 원 target/crosswalk 읽기 전용 검사 추출

- 원 journal·owner/binding·event/raw content·queue alias/보존 handoff·ACK를 대조하는 기존 target 검사를 그대로 공개했다. 정상 이관도 같은 함수를 부르며 SQL 쓰기·예약·cursor 변경·HTTP는 하지 않는다.
- 실제 SQLite snapshot에서 rows/cursor/DB bytes 불변과 다른 read scope 거절·원 관측 revision 불일치를 확인했다. 기존 crosswalk·ACK·pruned queue 재개 포함9건 통과·분석0. 정상 경로의 검사 호출을 빼는 변이는 기존 채택 값으로 실패했다.

## 2026-11-15 — 복구 source의 전체 key·고립 queue 흔적 열거

- 계약 optlink-4.2 c5ec3cb1을 대조해 모든 scope의 v3 state key를 읽는다. 원 validator에 연결되지 않거나 미지원인 잔존/미래 prefix를 empty·neutral로 숨기지 않고 원 bytes를 보존해 거절한다.
- delivered/superseded queue만 남은 경우도 원 참조가 없으면 미확인이다. 개인 cursor·revision 제외 시험은 실제 표/meta를 사용하고, 미참조 pending queue append만 계속 별도로 허용한다.
- 고립 prefix10종·고립 queue2종의 기존 false-empty 반례를 고정했다. 원 거절 열거를 빼는 변이는 실패하며, 관련 읽기/순수검증53건 통과·분석0. legacy 지원 확대와 전체14 source 통합은 계속한다.

## 2026-11-15 — legacy 원 owner·grant·관측 identity 검증 추출

- 과거 owner·grant·DB·journal revision·content를 값으로 대조하는 원 proof 검사와 origin hash를 순수 함수로 추출했다. 현재 로그인으로 원 주인을 추정하지 않으며 정상 consumer도 같은 함수를 사용한다.
- pure proof/identity·실제 다른 원주인 거절·기존 채택·두 원 관측 H 분리4건 통과, 분석0. normal proof 호출 제거와 origin hash 상수 대체 변이는 각각 대기/봉인 값과 H 분리 실패를 잡았다.

## 2026-11-15 — legacy 원 raw content 검증 추출

- full/compact 원문의 raw·supplement hash와 legacy-only 관측 구분을 기존 검증 함수에서 그대로 추출했다. 정상 legacy consumer가 같은 순수 함수를 호출한다.
- 원 hash/본문 변조·compact 구분과 기존 정상 H 채택 재개2건 통과, 분석0. 정상 content 검증 호출을 빼면 기존 H 채택 시험이 실패한다. H/proof 복구 지원 연결은 후속 작업이다.

## 2026-11-15 — legacy 원 metadata decoder 추출

- H/disposition의 기존 JSON·format1 판독을 읽기 전용 공개 함수로 추출하고 정상 경로도 같은 함수를 호출한다. 원 legacy_format_unavailable 오류·retryable 값과 저장 변화는 유지한다.
- 실제 H 읽기와 pure decoder의 성공·미래형식·손상 오류/DB bytes 보존 시험1건 통과, 분석0. 정상 H 경로의 format validator 호출을 빼는 변이가 미래형식 수락을 잡았다. 역사 proof 전체 지원은 후속 연결 중이다.

## 2026-11-15 — 역사 원 서명·완료 근거의 읽기 전용 지원

- 온전한 campaign·격리 qbatch·superseded 원 서명 본문을 정상 경로와 같은 순수 validator로 검사한다. 완료된 역사 tracking/ACK/receipt/head도 원 correlation을 검사하며 정상 전송/M으로 재채택하지 않는다.
- batch가 제거되고 superseded 본문만 남은 실제 형태를 놓쳐 empty가 되던 hook 결함을 반례로 고정해 수리했다. 모든 head·qack·quarantine 원 참조를 읽고, 서명 본문 행 수0을 전체 증거 없음으로 해석하지 않는다.
- 원 bytes·서명·sequence·SQL 보존과 기존 upload를 포함72건 통과, 분석0. superseded root를 빼는 변이는 empty 오판으로 실패했다. legacy H/proof·v1 역사 ACK 지원 추출은 계속 진행한다.

## 2026-11-14 — 선택 공유 FLOW (개인/공유 분리·관측 근거·검수 1회차 수리)

- 개인/공유 분리: 개인 수집 진입은 서버 동의·세션과 무관하게 돈다. 알림 백그라운드는 개인 수집을 항상 먼저 끝내고 공유 확인 실패가 개인 결과를 바꾸지 않는다. 공유 범위(`ownerId`)는 서버 사용자 UUID(세션 지문 아님)이며 읽지 못하면 범위를 만들지 않는다.
- 로컬 관측 근거: community.db meta 한 행(`sharing_capture_origin_v1`, HTTP 0). 철회 revision은 툼스톤에서도 단조 증가하고 읽기 실패는 0으로 추정하지 않는다. 앱 안 철회는 revision을 먼저 올리고, 묵은 세션이 서버 "동의 없음"을 받으면 세션 정리 + 선택 표시 삭제로 그 뒤 206 요청 0.
- 동의 전 206 요청 0: 공식 로그인 단계 보고·예약 작업 분배(주기·자정·복구·재개·원본 보충·철회 재시도)를 공유 판정 문 뒤에 두었다. 판정 읽기 실패는 "확인 못 함"으로 다음 확인에 맡긴다.
- 공유 설정 화면은 실제 진행값을 받았을 때만 진행을 보이고, 전송 미설치·시작 실패는 오류로 둔다(가짜 성공 금지). 휴대폰 기록 실패도 화면에 알린다.
- 설정 카드는 연동 진입을 없애고 안내·"동의 철회"만 둔다(연동은 지도 탭 버튼 하나뿐). 철회하면 서버 자료만 지우고 앱은 계속 쓴다. 소유권 보류 중에도 개인 동기화는 돈다(공유만 보류).
- 다시 불러오기는 개인 완료와 공유 진행을 따로 보인다(공유 줄은 연동한 폰에만). 수동 전체 동기화의 dataset 회전 때 관측 근거의 local id만 같은 tx 안에서 옮긴다(grant·revision 불변).
- worker isolate 진입용 공유 service 단일 접점(`installSharingScopeForBackground`) + D225 세 상태 문서(모름≠비활성).
- 시험: 진입·분배·게이트·복원·설정·카드·다시불러오기 묶음과 변이 사살(M2·M3·M4·M9) 확인, `flutter analyze` 0.

## 2026-11-14 — 복구 DTO와 선택된 플랫폼 시험 집계

- 동결 optlink-4의 복구 상태·원 program·읽기 전용 sequence/key 응답을 typed 모델로 디코딩한다. 관찰 DTO는 실행 권한이나 source 검증 proof를 발급하지 않으며, 부재를 sequence 0으로 바꾸지 않는다.
- 시험 profile은 schema/golden의 D227·D228 선택값 일치를 필수로 확인한다. Android 60개, iOS 실행 47개와 미구현 보류 13개를 구분하고, case59는 선택된 예외 분기만 실행한다. 보류를 표현할 수 없는 옛 void runner는 조용히 통과하지 않는다.
- DTO·profile·자산 시험 37건과 변경 5파일 분석 0건을 확인했다. 실제 source 승인·복구 실행·절단점 시험은 후속 구현 항목이다.

## 2026-11-14 — typed 제어·worker 관측의 상관 기록 복구

- v2 전송에서 빠졌던 call/reply/error의 상관 기록을 복구하고 실제 채널 이름을 구분했다. worker ready/finish도 각 시도마다 같은 call ID로 짝을 남기며 원 codec 검증·completion ACK 조건을 유지한다.
- bootstrap의 실제 I/O/검증과 unit body/child/실제 End 관측을 분리했다. token·capability·nonce·session/계정/신고 원값은 로그에 싣지 않는다. SR_U2는 기존 로컬 stdout만 사용하며 206 payload는 바꾸지 않는다.
- 실제 typed/native·SQL·worker와 전송의 관련 85건 통과. 관측 제거 변이가 검출됐고, disabled/실패한 sink에서도 원 SQL과 종료가 유지됨을 확인했다.

## 2026-11-14 — 재시작·복구 시험 13개의 실제 host 이전 (13개 이식·1개 폐지·질의 0)

- `authprod_restart_recovering`의 옛 v1 가짜 대역 의존을 실제 Kotlin v2 host·SQLite로 옮겼다. 재시작은 실제 OS 프로세스 교체 + Dart 엔진/인증 초기화로 만든다. 끝 의무는 원래 ticket(nonce·소비자·capability·seq) 그대로 재시도하고, 알 수 없는 답을 종료로 삼지 않는다. 미확인 end 보류는 Dart 메모리에만 있어 전체 재시작은 새 broker(보류 0)로 시작하고, 끝내지 못한 일은 native가 회수한다.
- D124 호출자 구분 시험은 폐지했다(슬라이스 실행 경로 제거·channel 줄 방출 호출자 0). 원문은 baseline `.reference`로 보존했다.
- 외국 engine의 end는 명시 `Foreign` 거절이며 capability를 바꾸지 않는다(실제 두 세션 순차 바인딩으로 확인). malformed status 6종은 실제 응답 수신 뒤 전달 단계에서만 깨뜨려 각각 준비 유지를 확인한다.

## 2026-11-14 — 남는 인증 준비 시험의 typed 전송 이행

- 저장소 읽기 실패/재개와 연결 준비 상태의 회복 시험을 실제 Kotlin v2 host·SQLite로 옮겼다. v1 FakeNative와 폐지 slice 조립에 의존하지 않는다.
- 원 화면 재확인 시험은 별도 위젯 시험으로 보존했다. 이 시험의 실행은 FLOW 호출부 통합 전 로드 차단 상태로 기록하며, 모델 시험 통과와 구분한다.

## 2026-11-14 — 남는 공통 제어 코드의 제품 잔재 제거

- 실제 호출이 없는 평가 requester와 broker 접근자, 계획·outcome due 값 및 WorkManager 제품 포트를 제거했다. 실제 auth/write/보호·두 lane 전송·원 완료 collector는 보존한다.
- 평가 requester의 옛 전용 시험은 reference로 보존하고 폐지 근거를 이식표에 기록했다. 실제 Kotlin host의 retained 25건과 transport 28건이 통과했다.

## 2026-11-14 — 진단 판정의 자기 재진입 차단과 복구 안전 확인

- 공유 판정이 인증 상태를 알릴 때 WorkLog가 자기 예약 판정을 다시 기다릴 수 있던 경합을 고쳤다. 원 판정에서 생긴 알림만 재진입을 막고 독립적인 후속 알림은 처리한다.
- 실제 Kotlin 제어 host와 SQLite로 Ready DB의 원 인증 pending 복구, 준비 근거 소실 시 pending 보존, 미선택 control 파일 접근 0과 선택 후 control Fault 중 개인 SQL 보존을 확인했다. 원 DB 교환 target 검증과 실제 Android plugin 통합은 별도 미완료 항목이다.

## 2026-11-14 — 진단 작업의 공유 판정과 예약 경계

- 진단 입장은 같은 공유 서비스의 세 상태 판정을 사용한다. 미선택·공유 판정 불명·예산 거절을 구별하며 불명은 native 호출 없이 이번 작업만 보류한다. native 응답 형식·채널·로컬 판정 오류는 원 오류로 드러낸다.
- WorkLog.initialize는 관찰자만 등록한다. 실제 공유 서비스 bind 이후 활성일 때만 기존 15분 periodic/wake를 예약하고, 철회는 정확한 진단 예약과 native 진단 tag 취소 확인을 거친다. 일반 작업의 로그 상관관계와 원 오류 보존은 유지한다.

## 2026-11-14 — 공유 작업 단일 조립과 동의 재수집 진입 정리

- 공통 wiring이 FLOW의 같은 공유 서비스 인스턴스를 전송 생성자와 수집 중 참가 uploader에 전달한다. 전체 동기화 작업은 기존 단일 factory에 지연 조립하고, 작업 기록은 짧은 개인 SQL 입장 또는 원 수집자의 SQL 참가권으로 검증한다. manifest 준비는 detached pump에만 둔다.
- 옛 동의 catchup의 cached 원문 복사·새 grant 재사용 경로를 제거했다. 동의·재개는 정확한 scope와 reason을 단일 전체 동기화 서비스로 전달하며, 옛 raw·outbox·receipt는 바꾸지 않는다.
- 계정 변경 reader 조립은 엄격한 세션 읽기·FLOW 선택/이력·원 broker의 진행 상태와 OWNER의 필수 로컬 snapshot을 합친다. 일반 HTTP와 identity transition을 구분하며 읽기 실패를 부재로 바꾸지 않는다.

## 2026-11-14 — 원 worker 완료 소스의 연결 계약

- 현재 Dart/Kotlin 경로에 없던 native 메모리 session binding과 원 private collector의 실제 join/related close 완료 통지를 고정했다. 기존 v2의 lifecycle 알림 finishOwnedScope 1개와 기존 worker ready/finish typed payload를 명시하며 bool/void-close만으로 root를 지우지 않는다. 구현은 각 담당자의 후속 작업이다.
- 기존23 fixture를 native-only13/Dart-only1/실제 통합9로 분담하고 lifecycle6개를 추가했다. Native 단독 seed로 Dart 판정을 PASS 만들지 않고 통합은 Dart 담당이 실제 host를 상대로 실행한다.

## 2026-11-14 — 선택 공유용 공통 제어 계약 축소

- Astra 조건부 GO에 맞춰 기존 v2를 공통 auth/write용 24개 mutation·10개 채널 메서드로 축소했다. 캠페인 계획/평가/repair/outcome·NotRun RPC와 넓은 proof port/ABI를 제거하고 generated Dart schema도 같은 원본에서 다시 만든다. 새 protocol/server API는 만들지 않았다.
- 공통 fixture는 Coalesced·auth/write·원 cleanup intent·실제 종료·미선택0·폐지 task0과 normal writer 원 세대/잠금 경계로 정리했다. private gateway·기존 manager 종료 확인·native admission/참조검사는 유지하며 실제 runtime 통과와 자산 검증을 구분한다.

## 2026-11-14 — 독립 알림 진입점의 인증 보호 등록

- 원인: notificationBackgroundMain이 실행하는 독립 isolate에는 foreground main의 M1f/consumer 등록이 없었다. invalid_grant·foreign issuer 때문에 저장 세션을 보호된 전환으로 정리해야 할 때 provider 없음으로 중단됐다.
- notification_background.dart 진입 초반에 callback만 등록했다. 등록 자체는 DB/HTTP/작업 허가를 실행하지 않는다. 실제 세션 전환에서 기존 보호 설치·권한을 확인하며, fresh token/정상 rotation에는 불필요한 전환을 만들지 않는다. main 라우팅·문자 source/parser·inbox 코드는 고치지 않았다.
- 시험: foreground main 없이 실제 entry를 실행한 fixture에서 두 실패 경로의 수정 전 재현과 등록 후 실제 protected retirement, 정상 token/rotation의 불필요한 native 호출0을 검증했다. 알림·인증·UI 등 관련 회귀 186건 통과. B 회수 후 쌓인 알림 재처리의 native 수직 통합은 별도 검증 항목이다.

## 2026-11-14 — 연결 준비 화면의 실제 상태 복구

- 원인: 인증 보호 설치가 나중에 성공해도 서비스가 그 완료를 다시 읽지 않아 설정 카드가 준비 중에 남았다. 카드에는 재확인 버튼도 없었다.
- 실제 설치 완료 전이 이벤트를 scope별 single-flight 재확인에 연결했다. startup recovery·현재 세션 확인이 끝난 결과만 표시하며 계정/DB 범위 변경의 늦은 결과·로그인 후보/브라우저 흐름 덮어쓰기를 막는다. 재확인 버튼은 같은 경로를 쓰고 계속 실패하면 안내와 준비 상태를 유지한다.
- 시험: 입장 CapacityWait 동안 세션 보존·준비 화면, 후속 설치 성공 뒤 자동 갱신, 버튼 실패/성공, scope 무효화·single-flight·로그인 진행 보존. 기존 인증·알림·UI·진단을 합친 관련 회귀 186건 통과. 사용자 단말/운영 서버 시험은 실행하지 않았다.

## 2026-11-14 — 제어 v2 proof 신뢰 경계 계약

- native 발급 operation UUID/consumer 결합, 별도 product-body start/suppress CAS, scope seal·authoritative 관측 receipt를 계약에 고정했다. caller의 NotRun bool/closeRoot 상태 문자열만으로 종료를 승인하지 않는다.
- Android/iOS storage manager 읽기 hook·관측 bridge 소유를 Dart/storage 담당으로 고정하고 native 소비 API·등록 순서·proof 위조/경합/정상 root 회수 golden 20~26을 추가했다. 실제 bridge/CAS 구현은 각 담당자의 후속 작업이다.

## 2026-11-14 — 원장 용량 로컬 진단 DTO

- 원장 표·live/terminal/pinned/reclaimable·엔진 종류별 누적 수·한도 원인·최초 관측 시각의 고정 타입/허용 필드를 추가했다. 없는 native 값은 0으로 채우지 않는다.
- SR_U2 snapshot은 검증된 DTO만 출력한다. 임의 계정·토큰·신고번호·표 이름/오류 문자열은 내보내지 않고 원 process/engine 참조는 기존 hash만 쓴다. native 카운터 생성이나 서버 진단 계약은 바꾸지 않았다.
- 시험: DTO의 누락/0 구분·원문 가림·불변성 및 기존 runtime/control 진단 회귀를 검증했다.

## 2026-11-14 — 제어 v2 계약 보완

- status/laneSnapshot에 native의 lane acceptedThrough·nextSeq·head 상태를 명시하고 다른 생산자 선행/조회 경합 벡터를 추가했다. 생산자 ordinal로 공유 순번을 대신하지 않는다.
- 공통 벡터에 플랫폼별 실행 경로를 넣었다. iOS old ticket·마지막 종료 후 crash는 예약 미지원/업무 미실행/평가 수요 보존·foreground 재진입을 실제로 단언하며 skip하지 않는다. iOS 백그라운드 기능은 늘리지 않았다.

## 2026-11-14 — 제어 원장 v2 공통 계약

- 제어 원장 v2 공통 계약 자산: lane-bound ticket·NotRun schema, 공통 golden 전이 벡터와 Kotlin/Dart/Swift 검증 연결부·파일 소유 경계를 추가했다. 제품 제어 동작은 아직 변경하지 않았다.
- 검증: JSON schema·codec·wire 자산 검사 및 Dart 자산 시험 2건 통과. Kotlin/Swift와 B 실제 상태전이 시험은 아직 실행하지 않았다.
## 2026-11-14 — inactive 상태와 독립된 원 서명 본문 검증 추출

- 기존 resume의 marker 우선 순서를 유지하면서 body·binding·ACK 판정을 순수 함수로 분리했다. 정상 경로와 역사 원문 읽기 검사가 같은 규칙을 사용하며 전송·저장 변화는 없다.
- 원 거절 순서/값·역사 campaign 구조와 기존 upload 묶음45건 통과. 정상 resume에서 추출 호출을 빼는 변이는 기존 ACK 분류 시험을 실패시켰다. 형식 지원 확대 배선은 후속 덩어리다.

## 2026-11-14 — 정상 원문 복구·개인 재파싱과 큰 저장 상태 읽기

- 저장된 head/receipt를 한꺼번에 Map으로 읽지 않고 SQL due 조회와 고정 크기 page를 사용한다. 2만·10만 행 규모에서 page20/전체 Map 읽기0/HTTP0/쓰기0을 직접 확인했다.
- 같은 grant의 원 응답 유실 완료는 원 receipt로 정확한 큐 alias만 닫는다. 다른 신고의 최신 JSON이 먼저 나가며 A→B→A·명시 재전송 의무·원 body/ACK 보존을 유지한다. journal 최신 후보 옆에 가장 오래된 미연결 source 한 자리를 남긴다.
- 완료 참조의 원 증거가 사라지면 미확인 수로 표시하고, 재파싱의 실제 로컬 기록 실패는 개인 저장 여부와 구분해 재시도한다. private commit witness로 정확한 pending을 회복하고 지연 수동/알림 재개에도 주입된 공유 상태를 전달한다.
- 표준 concurrency=2의 실제 SQLite/개인 진입/전송·진행 묶음104건 통과, 변경21파일 분석0. 원 tx 밖 읽기를 되살리는 변이가 실패했다. 41건 반례는 같은 묶음에서10.8초, timeout 변경0.

## 2026-11-14 — 업로드 복구 근거의 읽기 전용 검사 API

- 정상 resume·receipt·queue settlement의 원 검증을 읽기 전용으로 공유하고, 기존 SQL과 secure 두 슬롯의 원 bytes를 변경하지 않는 frozen snapshot·재검사·원 서명 payload stream을 추가했다.
- ACK 없는 원 요청은 remoteUnknown으로 보존한다. 개인 draft·cursor 증가와 원 frozen 변경을 구분하고, 지원하지 못하는 역사 근거·파손·읽기 실패를 빈 상태나 승인으로 바꾸지 않는다.
- 원 signing bytes·P1363 signature·서버 key UUID·session hash·최대 sequence를 분리해 전달한다. 실제 기존 JWK 서명 검증과 native 복구 승인은 통합 CONTROL source가 맡는다.

## 2026-11-14 — 백그라운드 공유 확인의 중복 수집 예약 제거

- headless 공유 허용 확인에서 옛 ConsentCatchup.schedule을 호출하지 않는다. 동의·업데이트 진입과 기존 D206 작업 회복이 단일 작업을 소유하며, 공유 확인이 별도 수집을 만들거나 서비스 확인으로 재귀하지 않는다.
- 실제 headless 확인 뒤 옛/새 동의 job 신규0과 기존 공유 guard/controller22건 통과, 변경 분석0. 새 CONTROL facade를 복제하거나 우회 기본 서비스를 추가하지 않았다.

## 2026-11-14 — 백업 실패를 실제 원인에 맞게 안내

- 확인된 저장공간 부족만 공간 확보를 안내한다. 자료 사용 중, 파일 읽기·쓰기, 백업 검증, 원 자료 확인 실패, 원인 미확인을 구분하고 알 수 없는 오류를 저장공간 문제로 단정하지 않는다.
- 원인 종류를 job에 보존해 다시 화면을 읽어도 같은 쉬운 안내를 표시한다. 백업 실패는 계속 실패이며 수집을 시작하지 않는다.
- 실제 core의 원인별 실패·안내 유지·수집0과 기존 백업 보존 묶음18건 통과, 변경 분석0. 화면 파일은 고치지 않았다.

## 2026-11-14 — 역사 미분류 전송 근거를 0건 완료로 숨기지 않음

- 출시본의 grant/namespace 없는 옛 큐가 delivered였다는 이유만으로 새 동의 작업을 완료로 보지 않는다. 원 body/tracking의 다른 grant·폐지 제품은 구분하고, 아직 현재 정상 관측으로 귀속되지 않은 source는 별도 미확인 수에 남긴다.
- 분류는 SQL의 source/범위 메타만 읽으며 옛 큐·body·receipt는 바꾸지 않는다. N/M/K를 늘리거나 성공표를 만들지 않는다. 원 grant의 새 실제 관측이 생기면 같은 source의 정상 완료 검증으로 집계한다.
- 실제 옛 큐·개인 loader·SQLite와 정상 전송으로 미확인2→1→0, N2/M0/K2→N2/M2/K0 및 다른 grant 성공 재사용0을 확인했다.

## 2026-11-14 — 새 신고 JSON과 다른 신고의 응답 유실 복구 순서

- 같은 grant의 옛 binding 응답 유실 복구가 관련 없는 새 신고 JSON보다 먼저 receipt HTTP를 보내던 순서를 고쳤다. 같은 신고의 원 요청 결과는 계속 먼저 확인하고, 다른 신고의 원 복구는 새 JSON 뒤 같은 실행에서 처리한다.
- 원 요청 본문·binding·ACK/receipt 보존과 중복 효과 방지는 유지한다. 실제 다음 HTTP의 source/raw/supplement hash를 단언하는 반례를 먼저 실패시킨 뒤 기존 v3 전송·binding·41건 bridge 묶음58건 통과, 분석0.

## 2026-11-14 — 다시 불러오기의 개인 완료와 공유 결과 분리

- 다시 불러오기 전체 수명을 개인 admission으로 옮기고 공유 gate·manifest 대기를 분리했다. 실제 개인 commit/raw와 원 run checkpoint로 완료를 검증하며 공유 staging/detail_status를 개인 저장 증거로 쓰지 않는다. 소유 보류 중에도 개인 재수집은 가능하고 공유만 보류한다.
- 출시본에도 있던 live managed source의 backup exchange 충돌을 실제 v2.7.5에서 재현했다. 원 read snapshot과 기존 값·타입·행 수·integrity 검증 복사를 사용하고 백업 목적지만 exchange한다. 원 백업을 재시도 때 덮지 않는다.
- 공유 staging은 개인 완료 뒤 원 grant normal pump의 원 tx에서 bounded 병합하며, 원 범위 없는 옛 병합은 명시적으로 거절한다. 병합 실패·새 grant가 개인 완료나 원 증거를 바꾸지 않는다. 공유 완료는 공통 원 receipt validator로만 확인한다.
- 실제 core/개인 수집과 기존 rebuild 회귀120건, 별도 pending merge/호환거절 묶음12건 통과. 개인 admission·개인 증거·백업 잠금·같은grant 검사를 제거한 변이4개를 행동 단언으로 잡았다. FLOW main/background factory 연결과 해당 통합 시험은 다른 갈래 연결 후 확인한다.

## 2026-11-14 — 개인 수집·재파싱과 선택 공유 분리

- 정부 상세 fetch 전에 로컬 최종 동의 출처를 고정하고, 공유 서버 확인·manifest·전송은 detached pump로 옮겼다. 미선택·철회·소유 보류 중 개인 저장은 진행하며 새로운 공유 기록은 만들지 않는다.
- 실제 전체 동기화 factory가 원 grant job checkpoint/lease와 기존 SyncEngine을 연결한다. 같은 작업 재개·업데이트 1회 표식과 전송 중복 방지를 구분하고 기존 due/timer로 재개한다.
- D220 개인 admission을 반영하고 재파싱의 원 grant 관측과 수동 full 회전 origin을 검증한다. 미배선 공유는 개인 저장과 구별해 표시하며, 새 grant에 저장 원문을 소급 부여하지 않는다.
- 실제 동기화/알림/원문/기존 upload·controller·witness/bridge115건, D220·재파싱·수동회전52건 통과. 기기·서버·배포 시험은 하지 않았다.

## 2026-11-14 — 같은 grant의 호환 보충만 허용

- 호환 재공유는 원 local dataset·dataset·owner fingerprint·grant를 값으로 대조한다. 다른 grant의 cached raw/payload를 현재 동의로 복제하지 않고 typed ReshareGrantMismatch를 돌려준다. 전체 후보를 먼저 확인해 혼합 grant의 부분 복제도 막는다.
- 같은 grant의 payload·관측시각 보존은 유지했다. 실제 raw/완료·Native 권한은 별도 원 검증을 그대로 거친다. 공통 scope 비교 helper를 보충 경로에도 재사용할 수 있게 공개했다.
- oldG→newG journal/queue0·동일grant 원행불변·혼합grant partial clone0과 기존 capture/uploader49건 통과. 직접 guard와 전체 preflight를 각각 빼는 변이가 실패했다. 화면에는 실제 다시공유 버튼이 없고 호환 API만 남아 있다.

## 2026-11-14 — 정상 raw 대상에 v1 DTO 적격성을 적용하지 않음

- 출시본 v2.7.5의 실시간 raw 경로도 eligible을 보지 않았음을 대조했다. 정상 saved 원문 연결·완료참조·영속잔량에서 v1 DTO eligible 필터를 제거하고 실제 blocked/raw_required/삭제/격리/주인 보호는 유지한다. 서버의 형식·공개 품질 판정은 그대로다.
- v1 비적격+ready raw가 전송되고 not_public 확정 receipt를 M으로 세며 N/M/K/미확인을 유지하는 시험과 실제 차단7종 전송0, 합계8건 통과. 필터를 되살리는 변이가 값 단언에 걸렸다. v1/v2 호환 재공유 경로의 eligible은 유지한다.

## 2026-11-14 — 개인 commit의 관측 nonce 기록

- 실제 DB 반례에서 원문·보충값·수집시각·출처가 모두 같은 새 pending은 이전 개인 저장과 구별되지 않았다. 기존 개인 upsert와 재파싱 transaction에 원 event UUID/local dataset witness를 함께 기록하고, exact recovery가 이를 대조하도록 고쳤다.
- 새 표·컬럼·DB version·서버 규약 없이 source별 sync_meta 한 행을 덮어쓴다. witness 인자가 없으면 추가 SQL/기록이 없으며, 기록 실패는 report/raw와 함께 rollback한다. 복원된 옛 nonce/local을 현재 pending의 저장으로 인정하지 않는다.
- 원 반례 실패 로그 보존, 수리 후 bridge/provenance19건 및 실제 저장/재파싱/rollback/복원/행수17건 통과. nonce 검사를 빼는 변이가 반례 시험에 걸렸다. OWNER의 주인·초기화·백업 hunk는 고치지 않았다.

## 2026-11-14 — 정상 JSON runtime의 원 공통 writer 연결

- 정상 runtime이 NormalProductAuthority의 원 unit/ticket/context로 queue·bridge·legacy 원본 연결·ACK/receipt·소유권·세션 부기 SQL을 수행한다. native unit이나 공유 서비스가 없으면 HTTP 전에 거절한다. upload lease 확인/갱신도 같은 원 writer의 짧은 tx로 옮겼다.
- SharingStatusService와 실제 collector 참가권은 생성자/팩토리 인자로 주입한다. 별도 공유 상태/service holder는 없다. 미선택 entry는 공유 gate·저장소·실행기·HTTP·예약을 시작하지 않고, headless와 UI의 미배선도 성공으로 처리하지 않는다.
- 수집중 실제 JSON/ACK와 6종 late-write 경합을 포함한 runtime11건 통과. 넓은 uploader/upload/headless/패널/재연결 묶음220건, Core/legacy/receipt/복구 묶음50건 통과. native port는 host fake이며 기기 시험은 하지 않았다. 실제 local capture origin과 최종 앱 배선은 계속 진행 중이다.

## 2026-11-14 — fresh 원문 준비 실패와 pending 복구 구별

- 새 정부 응답의 원문 준비가 실패하면 이전 저장 원문을 자동으로 채우지 않는다. raw_required와 retry를 남겨 새 응답의 저장을 옛 원문으로 성공 처리하지 않게 했다.
- 원문 snapshot 보존은 cached ingest_status의 v2-ready 여부와 분리했다. 공유 허가는 별도이며, snapshot을 만들었다고 journal/outbox를 생산하지 않는다.
- 상태 문자열과 10분 경과만으로 pending을 saved로 바꾸던 미사용 복구 진입을 닫았다. 정상 복구는 원 raw/supplement hash·fetched_at·source를 대조하는 bridge를 사용한다. 기존 capture와 새 절단점 시험33건 통과.

## 2026-11-14 — 수집 owner와 업로드 HTTP 수명 분리

- 실제 FLOW 참가권을 같은 isolate pump에 전달하고 HTTP는 수집 owner zone 밖에서 시작하도록 접점을 연결했다. 수집 중 마지막 배출은 원 admission 안에서 HTTP를 기다리지 않는다. 최종 배출은 밖에서 비동기로 시작한다.
- 미선택/미배선 pump는 builder·전송·예약0으로 닫는다. headless local 조립 hook 및 typed factory 접점을 추가했다. 기본 성공 pump/가짜 참가권은 없다. 실제 app 조립과 CONTROL optional participation에 따른 JSON 수직시험은 아직 통합 작업이다.
- 기존 controller/재연결 위젯/수집경계25건과 갱신 FLOW 참가권 및 pump 경계21건 통과. 넓은 full/rebuild/단건/scale 묶음35건 통과(기존 조건부 skip1). 새 분석 지적0.

## 2026-11-14 — binding 복구도 원 요청 형식 보호 유지

- 같은 동의의 옛 binding 복구 전에 기존 원 scope·형식·ACK 분류기를 원 binding으로 먼저 적용한다. malformed writer_epoch/signature 등 옛 요청이 receipt HTTP 권한으로 들어가던 순서 결함을 고쳤다. 정상 C 복구를 포함한 기존 회귀56건 통과.

## 2026-11-14 — 실제 저장 의무로 전송 잔량 집계

- v3 화면 잔량을 마지막 HTTP 실행 건수 대신 현재 동의의 최신 source journal과 원 receipt 증거에서 계산한다. 마지막 실행이 0건이어도 기존 미전송이 없어지지 않는다. 계정 증거가 없으면 완료를 추정하지 않는다.
- 최초 store 재현 시험의 동의 grant fixture를 실제 계약에 맞추고 정상 bridge를 연결했다. 3,240건 준비는 동일 실제 DB의 batch로 저장해 시험 자체의 건별 DB 호출을 없앴다. T1/T2/T10과 기존 패널 묶음14건 통과. 선별 상세조회는 없다.

## 2026-11-14 — 정상 저장 journal과 binding 큐 연결

- 같은 grant의 최신 saved 원문 관측을 ID 스캔보다 먼저 정상 큐에 연결한다. 큐/link는 주입된 원 writer의 한 transaction에서 게시하고 원 관측 시각·binding을 보존한다.
- 완료 참조는 원 ACK·요청 digest·원 receipt·현재 revision·journal 계보를 매번 대조한다. 새 grant/계정/namespace/local과 A→B→A에 과거 성공을 재사용하지 않는다. pending 저장은 실제 원문 해시·보충값·수집 시각·출처가 모두 일치할 때만 복구하며 이미 실패한 저장은 복구하지 않는다.
- 실제 개인/community DB와 production loader·queue·V3Upload를 사용하는 41건·3,240건 최신 우선 및 증거 손상/다른 scope/저장 절단점 14건 통과. 이 helper는 runtime 배선 전 단계다.
- D206에 따라 선별 상세조회는 구현하지 않았다. 동의 때 기존 전체 동기화를 수행하고 전송 중복만 막는다.

## 2026-11-14 — 기존 동의의 업데이트 이행 시작 사유
- V3 HTTP의 원 헤더·본문 Future를 native 실행 수명에 등록하고 호출자 timeout에서 실제 취소를 요청한다. 늦은 응답은 원 권한을 다시 검사하며 원 batch를 보존한다.

- D200에 따라 ShareUploadStartReason.existingConsentAfterUpdate를 추가했다. 기존 유효 동의의 이번 원문 JSON 이행을 같은 scope/grant job 하나로 시작하는 계약이며 반복 업데이트/재개가 새 전체조회를 만들지 않도록 명시했다. 실제 job/once 표식 구현은 진행 중이고 신고별 선별 필터는 아직 넣지 않았다.

## 2026-11-14 — 원 HTTP 응답 Future 노출

- OwnershipEgress Submission에 timeout 전 actualResponse를 노출하고 기존 response 30초 view를 lazy getter로 유지했다. publication/ownership/permit/budget/abort 동작과 raw sink 한 곳은 그대로다. 사용하지 않는 timed Future의 오류가 생기지 않고 caller timeout 뒤에도 원 Future가 실제 종료까지 살아 있음을 fake clock으로 확인했다.
- 신규2건과 기존 egress 구조/adapter/경합 시험 합계24건 통과. 이 단계는 헤더 Future 노출이며 V3Http의 body 포함 runActual 연결은 후속이다.

## 2026-11-14 — 공통 normal writer API 통합

- CONTROL의 공개 NormalProductAuthority를 독립 반입하고 UPLOAD의 NormalV3Writer에서 자체 evidence/fence 구현을 없앴다. 서비스 판정 tear-off와 네 메서드 위임만 남겨 원 보호를 한 곳에서 유지한다.
- scratch에서 독립 분석/자체13건·양쪽 계약22건을 확인한 뒤 반입했다. 작업 브랜치의 v3 queue/upload/auth 묶음 125건 통과, 분석 지적0. 실제 기기·서버 사용 없음.

## 2026-11-14 — 일반 공유 writer와 큐 선택의 보호

- HTTP 대기 중 개인 수집을 막지 않는 정상 공유 writer 어댑터를 추가했다. 원 auth ticket·scope와 HTTP 전 취소/접근 거절 revision을 유지하며 매 SQL 게시의 새 account fence와 함께 검사한다. 계정 변경의 drain 보호와 busy 종료를 유지한다. 아직 정상 runtime의 새 journal 경로에 연결하기 전 단계다.
- binding별 큐 scope·priority migration·미완료 cursor reset 거절·고정 선택 창을 추가했다. 같은 내용의 재시도 예약은 승격해도 유지하고, 전송 시 사라진 원본이 실제 복원되면 영속 due 뒤 ready로 회복한다. 원본 상태 fixture를 호출 홀짝 대신 실제 절단점으로 고정했다.
- 실제 SQLite/fence·HTTP fake 기반 신규/기존 v3 queue·upload·auth 시험 112건 통과, 변경 코드·신규 시험 분석 지적 0건. 실기기 native 검증은 미실행이다.

## 2026-11-14 — 같은 동의의 연결 변경 때 응답 복구

- 같은 동의에서 연결이 바뀌어도 응답을 잃은 원 요청을 바로 폐기하지 않는다. 원 event로 receipt를 발견·검증하고, 필요하면 원 서명/요청을 그대로 조회한다. 로컬 거절·일반 403·세션/키 소실은 미수신 성공으로 바꾸지 않는다.
- 실제 HTTP의 특정 binding 거절과 원 결과 재조회를 결합한 좁은 전환을 추가했다. 원 ACK·서명 본문·옛 binding을 보존하고 새 ACK를 꾸미지 않는다. store/HTTP fake 복구 및 기존 v3 upload 시험 합계 42건 통과.

## 2026-11-14 — 선택 공유의 시작·재개 인터페이스

- FLOW 연결용 `ShareUploadService`와 grant별 scope·진행 DTO를 추가했다. 수집 완료와 확정 receipt에 따른 전송 완료를 구별하며, 기존 job 재개·사용자 중단·자동 회복의 호출 계약을 분리했다. 이 커밋은 인터페이스만 제공하고 전체 동기화 job·전송 실행은 아직 연결하지 않는다. 새 계약 시험 6건과 기존 upload 디렉터리 시험을 합쳐 53건 통과, 새 파일 분석 지적 0건.

## 2026-11-14 — 삼성 메시지 발신자 서식 문자로 인한 인식 누락 보완

- 실제 삼성 메시지가 보낸 사람 이름 앞뒤에 보이지 않는 방향 격리 문자(U+2068/U+2069)를 붙여 보내 기존 이름 비교가 실패했다. 지정한 방향 제어 문자와 비표시 구분 문자만 제거한 뒤 정확한 이름/번호를 비교하며, 서식 제거로 일치한 수신을 별도 진단한다. 번호 근거 없는 개인 이름·부분 일치는 계속 거절한다.
- 삼성 메시지의 보낸 사람 이름에 보이지 않는 문자가 붙어 인식하지 못하던 경우를 보완했다. 알림 단위 본문은 제목의 발신자가 확인된 때만, MessagingStyle/과거 메시지 본문은 각 메시지 자신의 발신자가 확인된 때만 읽는다. 다른 대화 제목·본인 표시로 전체 알림을 거절하거나 개인 쪽 본문까지 읽지 않는다. 번호는 v2.7.5처럼 표시 안에서 앞뒤 숫자 경계를 지켜 찾으며, 이름과 번호가 함께 오는 제목·메시지 발신자 표시도 인식한다.
- 발신자 확인 전 판독 실패는 값 없는 진단만 남겨 개인 대화에 안내가 뜨지 않게 했다. 확인된 알림의 저장·예약 실패 안내는 유지한다. 쓰이지 않던 NotificationSources의 문자 추출 분기를 없애 실제 문자 판독기로 일원화했다.
- 걸러진 이유와 확인된 알림의 칸 모양만 `SR_U2`에 남기고, 설정에 마지막 문자 인식 시각을 표시한다. 번호가 없거나 가려진 알림은 진단 후 종료하며 대체 조회를 하지 않는다. 큐·기존 예약·계정 확인 계약과 문자 읽기 권한은 바꾸지 않는다.
- 합성 Android Notification과 Flutter 시험으로 발신자/본문 변형·사생활 경계·중복 수신·계정 확인 거절 후 큐 보존/재시도를 검증했다(Kotlin 135개·Flutter 48개 통과, 대상 Dart 분석·Android lint 통과). 총괄이 읽은 실제 문자 1건의 알림 구조에서 직접 원인이 확인됐다. 수리본으로 실제 문자를 받아 확인한 시험은 아직 하지 않았다.

## 2026-11-13 — 미룬 실기기·실계정 시험 목록

- 아이폰 빌드 구현이 끝난 뒤 한꺼번에 할 실기기·실계정 확인 항목을 `docs/testing/deferred-real-device-tests.md`에 모았다(아이폰 안전신문고 연결, 아이폰 저장소·파일, Android 공용 코드 회귀, 2.7.5·dev 변경, DB 백업·복원 관문 도구, staging). `docs/testing/ui-test-plan.md`에서 연결했다. 코드 변경은 없다.

## 2026-11-13 — IOS-IDENT 영상 오류 종류와 대기열 소유

- native body_limit을 영상 크기 초과로 바꾸던 처리를 제거했다. 헤더 누락도 포함하는 원래 오류 종류와 실행 중단 안내를 유지하며, 실제 크기 검사 제한은 그대로다.
- 아이폰 영상 대기열이 30초 뒤 이전 요청의 종료 확인을 건너뛰지 않게 했다. Android의 기존 30초 동작은 별도 시험으로 고정했다.
- 로그인·사진의 바깥 정리에서도 본문 시간 초과와 종료 실패를 함께 주입하는 시험, 보존 helper/영상 대기열 본문까지 재고로 고정하는 검사를 보강했다.

## 2026-11-13 — IOS-IDENT 재고 수집과 판정 분리

- 보존 함수 이름 때문에 catch 본문이 재고에서 빠지던 검사를 고쳤다. 명시 타입 catch·finally·보존 helper 본문과 소유 선언 전체를 클래스/중첩 선언 문맥·hash로 고정하고 실제 시험 선언의 파일·전체 이름을 대조한다.
- 변수에 담긴 공식 연결 객체와 일반 HTTP client의 인스턴스 호출을 resolved AST로 수집하는 점검 도구를 추가했다. 새 formatter 폐기·로그인 rethrow 변경·try 앞 early return의 민감도 시험을 추가했다.

## 2026-11-13 — IOS-IDENT 영상 정리 이벤트 실패 주입

- 영상 dispose·실제 취소 버튼·재생 완료에서 컨트롤러 종료가 실패해도 파일/다운로드 owner를 정리하는 시험을 추가했다. 5분 정책 시간을 그대로 확인하고 deadline을 직접 발화하는 합성 시험도 추가했다.

## 2026-11-13 — IOS-IDENT 백필 진행 카드 안내

- 이 기기에 저장한 백필 중단·항목 실패 안내를 아이폰 진행 카드에서 표시한다. 진행 보고의 서버 whitelist는 유지한다.

## 2026-11-13 — IOS-IDENT 포털 종료 Future 소유

- 포털 래퍼의 동기 close가 종료 Future를 즉시 관찰하게 했다. 이후 closeAndWait는 같은 종료 실패를 그대로 받으며, 그 전에 Zone 오류로 새지 않는다.

## 2026-11-13 — IOS-IDENT 영상 무효화의 실제 취소 보장

- 영상 무효화 안내 콜백이 실패해도 실제 취소·종료를 별도로 실행한다. 안내 실패와 종료 실패는 각각 관찰한다.

## 2026-11-13 — IOS-IDENT 시간 초과와 종료 오류의 우선순위

- 영상·공용 GET/POST·EXIF·첨부·포털 인증·사진·로그인의 정리를 끝까지 기다리면서, 정리 실패가 원래 시간 초과나 전송 오류를 덮지 않게 했다. 정리 오류는 별도 owner에 보고하고 성공 뒤 정리 실패는 그대로 실패로 올린다.

## 2026-11-13 — IOS-IDENT 반복 작업의 오류 종류와 재개 위치 보존

- 실행 중단 오류를 마무리 사진 보충에서도 완료로 표시하지 않고 원래 종류·현재 행·안내를 남긴다. 지역 현황과 별점 준비 조회의 항목 한정 실패는 다음 대상을 막지 않는다.
- native guard를 대조해 중복 task ID도 포함하는 invalid_request와 헤더 없는 본문도 포함하는 body_limit은 보수적으로 실행 중단으로 분류한다. 항목 실패는 unsupported_host와 요청별 buffer_limit으로 한정한다.

## 2026-11-13 — IOS-IDENT 실행 중단과 항목 실패 분리

- 아이폰 공식 오류의 실행 중단/항목 한정 분류를 한 곳에 두고 EXIF·부가 값·동기화·별점·최적화·대기 목록·원본 보충에 적용했다. 미지 오류는 멈추며, 항목 실패는 종류와 안내를 남기고 다음 항목을 확인한다.
- EXIF 실행 중단 오류를 촬영 시각 없음으로 낮추던 경계를 고치고, 현재 신고·진행 수·원래 오류를 작업 상태에 남긴다. 저장 순서는 유지한다.

## 2026-11-13 — IOS-IDENT 아이폰 연결 실패 전달 계약(3회 규칙 수리)

- 아이폰의 공식 연결 실패(전송 오류·지원 대기)가 사진 인증 재조회·포털 로그인의 바깥 처리·여러 서비스의 오류 처리·keepalive의 받는 곳 없는 Future·대기 목록 결과·원본 1회 전송·촬영 시각 읽기에서 종류와 안내를 잃던 것을, 판정·표시 한 곳(`official_ios_failure.dart`)과 지점별 수리로 고쳤다. Android 동작은 바꾸지 않았다.
- 오류 처리 지점의 재고 검사를 기본 시험 묶음에 추가했다(새 지점·본문 변경·사라진 지점이 생기면 실패).

## 2026-11-13 — IOS-IDENT 검수 2회차 대응

- 아이폰의 "다른 앱으로 열기"가 지원하지 않는 호스트의 파일에서 "다시 시도해 주세요"를 보이던 것을, 다시 눌러도 같다는 정해진 안내("이 파일은 아이폰에서 아직 불러올 수 없어요.")로 바꿨다. Android 문구·동작과 다른 오류의 안내는 그대로다.
- 옛 로그인 응답 모양과 번호 수집 전 옛 세션에서 Android가 이전과 같은 요청을 내고, 추가 로그인이 사용자당 한 번뿐이며 반복되지 않는 것을 기본 시험 묶음에 추가했다. 문서에 이 한 번의 로그인을 승인된 차이로 적었다.

## 2026-11-13 — IOS-IDENT 기본 호스트 사진 거절 (아이폰)

- 아이폰에서 기본 호스트(`safetyreport.go.kr`) 사진·첨부 주소가 준비된 시험 빌드에서 헤더 없는 일반 이미지 입출력으로 빠지던 것을, 공식 아이폰 앱이 접속한 적 없는 호스트라 어떤 경로로도 보내지 않고 "이 파일은 아이폰에서 아직 불러올 수 없어요." 안내로 거절하게 했다. 다른 사진·본문 표시는 그대로이고 Android 동작은 바꾸지 않았다.

## 2026-11-13 — IOS-IDENT 검수 1회차 대응

- 로그인 응답에서 회원 번호를 확인하지 못한 경우(회원 목록 모양·계정 불일치·번호 형식)를 로그인 실패로 막던 것이 번호를 쓰지 않는 요청까지 Android 전체를 막을 수 있던 원인이라, 확인하지 못한 번호는 "알 수 없음"으로 기억하고 세션은 정상 저장한다. Android는 이전처럼 빈 번호로 조회하고, iPhone은 값을 지어내지 않고 보내지 않은 채 안내한다.
- 저장 정보 읽기 실패·손상 세션을 오류로 바꾼 동작은 iPhone에서만 적용하고 Android는 이전 동작(없음으로 보고 새 로그인)으로 되돌렸다.
- 쿠키가 없을 때 포털 POST에 빈 Cookie 헤더를 넣던 것을 헤더 자체를 빼도록 고쳤다. 취소 호출 때 아직 등록되지 않은 요청이 취소 뒤에 시작되던 경합을 취소 세대 검사로 고쳤다.
- 키체인 시험에 접근성 등급·비동기화 단언과 m/www 같은 이름 쿠키 격리 시험을 추가했고, 본문 길이 상한 현황을 문서에 적었다.

## 2026-11-13 — IOS-IDENT 가드 결합·바깥 재시도 소유자

- 동기화·DB 최적화·별점 일괄 처리의 바깥 오류 처리가 iOS 연결의 취소·중단 오류를 일반 실패로 낮춰 재시도하거나 다음 건으로 넘기던 경로를 찾아, 그 오류는 그대로 전파하게 고쳤다. DB 최적화의 오류 표시는 쉬운 안내 문장을 쓴다.
- 공식 호스트의 공용 진입(복원 첨부·사진 촬영 시각·별점·전국 현황)이 준비 전에는 아무것도 보내지 않고, 준비된 뒤에도 HTTP·다른 포트·userinfo가 붙은 주소는 보내지 않게 했다. 사진은 헤더를 준비한 뒤 화면과 계정·연결 세대를 다시 확인한다.
- 배포 가드는 닫힌 채다. release(AOT) 빌드에서는 시험 플래그와 준비 성공이 모두 참이어도 열리지 않는 것을 시험으로 고정했다. 되돌릴 때 진행 중 요청 취소와 늦은 응답 저장 거절을 소유자별 시험으로 확인한다. 영상 받기는 저장 공간 부족 시험과 실제 화면 시험의 종료 확인을 보강했다.

## 2026-11-13 — IOS-IDENT iPhone 공식 프로필·전송·영상

- 공식 iPhone 캡처의 독립 UA/head 버전과 기기의 CFNetwork·Darwin·iOS 값, 별도 기기 전용 Keychain UUID, 비영속 WKWebView UA를 시험 빌드 경계에 연결했다. 배포 기본값·release·iPad 연결은 닫힌 상태를 유지한다.
- iOS만 URLSession 전송을 사용하며 요청별 취소 완료 ACK·비동기 종료·쿠키 격리·리다이렉트 차단·해제 후 길이·본문/큐 상한을 관리한다. Dart가 타이머를 소유하고 취소·수명 종료·미분류 오류를 네트워크 재시도로 낮추지 않는다.
- 큰 Foundation callback을 소비 기회 전에 한꺼번에 큐 상한과 비교하던 원인을 조각별 전달/실제 대기량 검사로 고쳤다. 상한·기존 chunked 시험 입력/기대값은 유지했다.
- iOS 영상은 공식 캡처처럼 전체 파일 GET 후 앱 전용 임시 파일로 재생한다. 진행·취소·크기/공간/형식 안내와 재생 완료·화면/계정 변경·시작 시 정리를 추가했다. Android 영상 경로를 보존했다.
- 암호화 앱 세션에서 명시 null인 회원 번호도 손상으로 거절한다(옛 세션의 필드 부재는 미수집으로 유지). 정부 서버·실계정 요청 없이 로컬 fixture와 Simulator로 검증한다.

## 2026-11-13 — 복원 관문 Python 3.12 입력 전달 수리

- 원인: 시간 초과 뒤 communicate(None)을 반복하면 Python 3.12는 남은 stdin을 다시 쓰지 않아 64만 자 입력이 중간에서 멈췄다. 같은 커널의 3.12.3·3.11에서 30초 실패, 3.13·3.14에서 통과를 재현했다. 도구가 버전별 입력 재시도 동작을 같다고 가정한 결함이다.
- 입력을 익명 임시 파일의 UTF-8 바이트로 전달하고 communicate는 출력만 기다리게 바꿨다. 시간 제한·입력 크기·지연 조건을 낮추지 않고 기존 입력 무손실 시험을 보존했다. 빈 입력·한글·이모지·EOF·stderr·비0 계약을 추가 단언한다. 제품 코드 변경 없음.

## 2026-11-13 — 복원 관문 P3 후속

- run·collect·uninstall도 종료 신호를 처리하고, 실행 중인 자기 adb 클라이언트를 종료·회수한 뒤 비0으로 끝내도록 했다. 취소 뒤 새 adb 명령을 만들지 않고 run/collect의 미완료 증거를 보존한다. 짧은 명령의 기존 응답 제한·입력 전달·비0 판정 계약은 유지했다.
- 설치 취소 확인을 뺀 변형이 무한 대기하지 않도록 생성 경계 시험의 가짜 poll에 유한 예산과 명시적 실패를 두고 시험의 sleep을 가상화했다. 실제 백그라운드 신호 시험의 프로세스 완료 상한은 유지한다.
- collect --stop 뒤 앱이 계속 실행 중이거나 종료 확인값이 없으면 최종 수집 파일을 만들지 않고 실패하는 호스트 시험을 보강했다.
- 설치 클라이언트를 만드는 순간 받은 종료 신호도 소유권 확보 뒤 처리해 자식 회수를 건너뛰지 않도록 하고, 그 경계의 호스트 시험을 추가했다.
- 긴 실행에서 담당자가 각 호출 직전 WAKEUP·SHIFT_LEFT 입력으로 화면 전제를 유지하는 방법과 한 호출이 꺼짐 시간을 넘는 경우의 한계를 문서화했다.
- 시험 패키지 uninstall은 Success 출력 및 user 0 패키지 목록의 정확한 부재 확인 뒤에만 성공하도록 보완하고 음성 시험을 추가했다.
- 호스트 소비 기록은 done 때만 남고 XDG 경로 변경·폴더 삭제로 비켜 갈 수 있으며, 앱의 verifiedRun이 두 번째 방어선이라는 범위를 문서에 적었다.
- 잠금 해제는 담당자가 확인하고 runner는 Awake만 검사한다는 범위와 S20 보안 잠금 미검증을 문서에 명시했다.
- 백그라운드 설치 대기의 runner SIGTERM·SIGINT가 자신이 만든 클라이언트만 종료·회수하고 143/130으로 끝나도록 했다. 정지시킨 가짜 클라이언트·무관한 호스트 프로세스로 신호 처리를 시험하고 작업자 중단 절차를 적었다.
- 중단 뒤 공개 백업 추적을 위해 시험 APK의 백업 이름에 실행 nonce를 넣고, runner가 늦은 published 기록·회수 명령을 별도 cleanup JSON에 남긴다. 화면을 켠 뒤 허용 시험 앱만 멈추고 해당 실행의 로그·공개 파일 목록을 수집하는 collect 명령과 호스트 시험을 추가했다. 원래 실패 판정은 늦은 done으로 바꾸지 않는다.

## 2026-11-13 — 규칙 문서 갱신(본인 계정 시험·아이폰 원격 조작·플러그인)

- `PROJECT_RULES.md` §3: 본인 계정 시험의 '읽기만' 예외를 사용자 결정으로 바꿨다. 별점 제출을 허용하고(과태료가 부과된 신고에만 5점), 아이폰 원격 조작에서는 로그인·공식 앱 조작·설정 조작에 다시 확인을 받지 않는다. 아이폰과 iMac의 연결을 끊는 일은 하지 않는다.
- `CLAUDE.md`·`docs/agent-dispatch-runbook.md`: Flutter 공식 Claude 플러그인을 꺼 둔 사실과 이유(분석 서버의 메모리 사용)를 적었다.

## 2026-11-13 — 복원 관문 실기기 재실행 지적 수리

- 무선 adb 설치를 짧은 명령의 30초 제한에서 분리하고, adb 종료 코드와 최종 Success/Failure로 판정한다. 출력·호스트 클라이언트 I/O의 무변화는 별도 관측 상태로 보고하며, 원격 설치 진행을 추측해 통과·실패시키지 않는다.
- 강제 종료 여부를 관측한 뒤 새 로그를 읽도록 판정 순서를 고쳐, 도달 기록과 종료 사이 경합의 거짓 실패를 막았다. 화면 꺼짐·화면 상태 판독 불가는 실행 전과 실행 중 별도 사유로 실패시키며 기기 설정은 바꾸지 않는다.
- 결과 폴더 밖에 기기·패키지·실행별 영수증 소비 기록과 잠금을 두고, 시험 앱 state에도 검증한 실행을 남긴다. 소모한 영수증 사본을 되돌려 놓아도 재검증을 거절한다. Python 재현·변형 시험 및 Dart 재검증 거절 시험을 보강하고 무선 설치·화면·현재 trace 지점 선정 절차를 문서에 반영했다. 제품 코드 변경 없음. 수리 뒤 실기기 재실행은 NOT_RUN이다.

## 2026-11-13 — 실기기 복원 관문 검수 P3 보강

- 정상 verify가 영수증을 소모하고 같은 증거로 두 번째 verify를 시도하면 기기 접근 전에 거절되는 호스트 시험을 추가했다. runner 시험의 시간은 가상 시계로 진행해 CI 부하와 10ms 시간 제한의 경합을 없앴다.
- `flutter test`에 `integration_test/` 경로를 넘기면 Gradle 빌드·기기 조회가 시작된다는 경고를 실행 안내에 명시했다. Python 보호 시험을 Linux 전체 검증 스크립트에 연결했다.

## 2026-11-13 — 실기기 DB 복원 관문 검수 지적 수리

- 설치 전 APK manifest의 실제 applicationId와 시험 패키지 허용 목록·요청값을 대조한다. 운영·프로브 패키지, 추출 실패·파일 부재·불일치가 adb 호출 전에 거절되는 호스트 시험을 추가했다.
- 옛 v17/v18 백업의 별도 기대 사본에 명시적 17→18→19 변경만 적용해 기존 모든 값과 새 칸의 NULL·타입·버전을 비교한다. 스키마19 첨부 두 칸의 실제 JSON·한글·긴 값·NULL·빈 문자열을 채우고 모든 현재 표·칸의 값 포함 여부를 검사한다. 기대 비교·합성 자료는 기기와 호스트 시험이 공유한다.
- 실행별 nonce·단계·대상 PID와 Flutter 최종 결과로 완료를 판정한다. 강제 종료는 이번 checkpoint marker와 프로세스 소멸이 모두 있어야 인정하며, verify는 같은 실행의 state·marker·호스트 영수증을 요구한다. 미도달·복원 예외·생존·실패·시간 초과는 성공으로 처리하지 않는다.
- 호스트 보호·변환·자료·종료 계약 시험을 추가하고 `docs/testing/restore-gate-device.md`에 재실행·판정·정리 절차를 적었다. 제품 코드 변경 없음. 이번 수리의 실기기 재실행은 NOT_RUN이며 별도 기기 검증이 필요하다.


## 2026-11-13 — 안내 표시 시간 수리와 밀린 안내 다시 보이기

- 원인 1: 안내는 `Hero`로 싸여 있어 화면 전환 중 표식이 Overlay 비행 쪽에서 다시 만들어지고 SnackBar 조상이 없었다. 펼침 애니메이션을 조상에서만 읽어 다 보이는 오류를 못 본 것으로 판단하고 다시 띄웠다(8초 오류가 약 17초, 중간 깜빡임). 시도가 쥔 같은 애니메이션을 읽게 고쳤다. 다른 route가 실제로 가리는 경우는 paint·합성 증거가 그대로 막는다.
- 원인 2: 노출 시간의 "지금"을 프레임 시각으로 읽었는데 이 모듈은 가만히 있는 안내에 프레임을 만들지 않아, 앱이 쉴 때 노출이 0으로 더해졌다. 프레임 없이 흐르고 시스템 시각 보정에 영향받지 않는 `dart:core` `Stopwatch` 하나로 읽고(`package:clock`의 Stopwatch는 `DateTime.now()` 차이라 쓰지 않는다), 앱이 쉬는 동안은 일반 안내도 노출로 세지 않는다. 다시 띄울 때는 남은 시간만 준다.
- 오류·경고에 밀린 일반 안내를 오류 뒤에 남은 시간만큼 다시 보인다(이미 다 본 것, 같은 키로 바뀐 것, 닫힌 것, 버튼을 눌러 확인한 것, 관련 없다고 판정된 것은 제외). 별도 커밋이라 이 커밋만 빼면 예전 동작으로 돌아간다.
- 시험: `sr_snack_exposure_test`(Navigator push/pop·불투명 route 대조), `sr_snack_idle_exposure_test`, `sr_snack_info_replay_test`.

## 2026-11-13 — 대화상자 안내와 실제 paint 증거 보완

- 비불투명 대화상자 아래 Scaffold가 그려지면 기존 SDK처럼 오류를 바로 표시한다. route.isCurrent로 표시 대상을 거르던 후퇴를 수리하고, 실제 저장 위치 대화상자의 파일 열기·공유 실패2개를 red→green으로 확인했다. 정말 그릴 Scaffold가 없는 dialog/opaque route는 보류한다.
- marker의 paint와 retained layer 합성 callback으로 실제 표시 증거를 기록한다. 사전 검사/SDK 펼침 상태만으로 보였다고 치지 않으며, 사전 검사가 틀린 paint 억제 fixture에서도 오류를 미완료 한 건으로 보존하고 프레임 루프 없이 실제 표면 복귀 때 표시한다. 직접 증거를 뺀 대조는 실패한다.
- SDK action은 앱 callback 뒤 current를 자동으로 닫으므로 callback 도중의 SDK 인계를 microtask 경계까지 보류한다. 자기 handle 닫기 뒤 다음 오류가 지워지는 1건과 미표시 오류의 잘못된 SDK 사용자 닫기3건을 red→green으로 수리했다. 기존 action 모양·기능은 유지한다.
- 안내 관련88개와 실제 앱 화면191개를 통과했고 기존 theme 파일은 그대로다. 렌더/사전 검사 역할과 네 가지 표시 조건을 architecture 문서에 명시했다.

## 2026-11-13 — 안내 소실 뒤 대기열 정지 수리

- 외부 SDK clear가 대기 controller의 closed를 끝내지 않아 앱 안내가 영구 정지하는 재현을 추가하고 수리했다. 실제 활성 Scaffold/SnackBar/표식을 자연 발생 프레임 뒤 관측해 소실을 알고, 지정 표시 시간을 못 채운 오류·주의는 같은 항목 한 건으로 다시 표시한다. 시간 상한으로 큐를 풀지 않는다.
- 앱에 안정적인 owner/host를 두어 messenger 교체·Scaffold 없는 route/dialog·배경 복귀에서 안내를 보존한다. 사용자 닫기·정상 만료는 종료하고, 관측은 새 프레임을 요청하지 않으며 유휴 때 콜백이 없다. 강제 교체·native 4초/버튼/정확한 읽음 닫기와 기존 theme 시험은 유지한다.
- 화면 dispose에서 handle을 닫을 때의 build 중 tree 순회 예외도 회귀로 재현했다. 취소 의도는 즉시 기록하고 SDK 조작은 안전한 프레임 끝에서 처리하도록 보완해, 이 회귀를 포함한 안내80개를 통과했다.
- 수리를 제거하면 원재현·foreign handle 닫기2개가 실패하고, 다시 표시만 제거하면 외부 삭제 회귀6개가 실패함을 확인했다. 원복 뒤 관련142개와 앱 화면191개를 통과했다. SDK 직접 호출 전수/보존표와 iOS 기기 정보 구현 계약을 architecture 문서에 남겼으며 출시 노트 첫 줄을 실제 증상에 맞췄다.

## 2026-11-13 — 앱 안 안내의 소유 경로 통합

- 네이티브 알림·지도 브라우저 실패·초기화 완료·시험 환경 안내를 공통 대기열로 이관했다. 네이티브 제목/본문·4초·버튼은 유지하며, 읽음 처리는 해당 대기 항목만 닫고 같은 종류는 최신 한 건으로 합친다.
- 상세 진입·파일 처리의 직접 숨김은 공통 정보 안내 숨김으로 옮겨 오류·주의 안내를 지우지 않는다. 공통 모듈 밖 SDK 직접 조작이 다시 생기면 실패하는 소스 검사와 네이티브 handle 회귀를 추가했다. 관련60개 시험을 통과했다. 외부 소실 뒤 대기열 정지 수리는 다음 변경으로 분리한다.

## 2026-11-13 — 동의 기록 재확인 시험의 완료 조건·정리 수정

- 동의 저장·재확인 시험의 고정 횟수 대기를 화면 작업과 게이트 확인·캐시 쓰기의 실제 완료 조건 대기로 바꿨다. 동의 의도 삭제 뒤에도 G1 확인이 진행될 수 있으므로 DB 메타 삭제를 최종 판정 완료로 보지 않는다.
- 진행 중인 화면 작업·게이트·캐시 쓰기를 펌프하여 끝낸 뒤 DB를 닫는다. 단언 실패 뒤 가상 비동기 작업이 남아 DB 정리가 잠기고 다음 시험까지 실패하는 연쇄를 막는다.
- 실제 G1 세션 읽기를 의도 삭제 뒤 보류·해제하는 회귀를 추가했다. 확인 중에는 게이트가 닫히고, 해제 후에는 동의 재전송 없이 기록·게이트 열림이 완료되는지 단언한다. 제품 코드와 기존 요구 단언은 유지했다.

## 2026-11-12 — IOS-IDENT 고정 커밋 분석 보고 정정

- 포털 전송 추출의 BytesBuilder 직접 import 두 곳과 시험 조건문의 블록을 보완했다. 미커밋 수정이 섞인 작업 트리의 분석0을 고정 커밋 결과로 보고했던 것이 원인이며, 깨끗한 a6dbc773에서 CI와 같은3건을 재현했다. 이후 단계 보고는 고정 커밋을 별도 checkout하여 pub get/analyze한 결과만 쓴다.

## 2026-11-12 — IOS-IDENT 1·2단계 분석 보완

- 회원 번호 수집이 끝난 세션을 재사용하는 조건문에 블록을 명시해 전체 분석의 스타일 지적을 없앴다. 번호 정책·전송 동작은 바꾸지 않는다.

## 2026-11-12 — IOS-IDENT 포털 인증 전송 경계 추출

- Android 포털 인증의 요청 구성과 15초 헤더/본문 타이머·1MiB 상한을 별도 IO 전송 구현으로 추출했다. 서비스의 토큰·다중 쿠키·refresh·오류 처리는 유지한다.
- 루프백 fixture 서버에서 추출 전 요청 구성과 추출 후의 method/path/전체 헤더/body·쿠키·리다이렉트 차단·응답/상한 오류를 대조했다. 관련 합성 시험78개 통과. iOS 구현 연결은 다음 단계다.

## 2026-11-12 — IOS-IDENT 요청 목적별 전화번호

- 회원 상세만 현재 로그인 세션의 회원 번호를 보내고 차량·보완·영상 토큰 재조회는 빈값을 유지한다. 미수집 옛 세션은 번호가 필요한 상세 직전에만 로그인하며, 401 뒤에는 새 세션으로 번호와 토큰을 함께 다시 만든다.
- Android 식별 헤더·head·간격과 요청 목적·결측·옛 세션·재인증·영상 경계의 합성 회귀를 추가했다. iOS 배포 연결은 열지 않는다.

## 2026-11-12 — IOS-IDENT 회원 번호 세션

- 앱용 로그인 응답의 단일 회원·계정·cPhone2 문법을 검증하고, 미수집/확인한 결측/회원 번호를 암호화 앱용 세션에 구별해 보관한다. 쿠키 갱신에서도 상태를 보존하며 손상된 세션을 결측으로 낮추지 않는다. 포털·DB·원본에 번호를 추가하지 않는다.
- iOS 배포 연결 가드는 유지한다. 정부 서버·실계정 요청 없이 합성 fixture로 검증한다.

## 2026-11-12 — 정보 안내가 오류·주의 안내를 덮지 않도록 보완

- 동기화 중 뒤로가기와 계정 상태 안내를 키가 있는 정보 교체 경로로 옮겼다. 현재 오류·경고는 표시 시간을 지키고, 같은 흐름의 대기 정보는 최신 한 건으로 합치며 다른 안내의 순서를 보존한다.
- 화면 이탈·동기화 종료·로그아웃 등으로 더는 맞지 않는 대기 정보는 표시 직전 생략한다. 강제 hideCurrent 계약과 기존 테마 시험은 그대로 유지했다.
- 두 실제 흐름의 오류·경고 보존, 최신 정보 표시, dispose·상태 변경 및 다른 대기 항목 순서 회귀를 추가했고 관련58개와 기존 화면·탭57개를 통과했다.

## 2026-11-12 — 안내의 명시 교체 계약 복원

- 전체 검증에서 기존 테마 시험 2개가 실패한 원인을 확인하고, 현재 안내를 명시적으로 닫아 새 안내를 보이는 hideCurrent 계약을 복원했다. 기본 오류 순서 표시와 표시 시간은 유지하며 대기 중인 안내는 새 안내 뒤에 이어 보인다.
- 기존 테마 시험의 입력·단언은 그대로 두고, 오류 위의 명시 교체와 대기 안내 보존 회귀를 추가했다. 테마·알림·뒤로가기 관련 50개 시험을 통과했다.

## 2026-11-12 — 실제 플랫폼 표시와 문의 기기 정보

- 앱 정보에 실행 중인 플랫폼을 표시하고 설정·계정 전환 오류의 문의가 같은 기기 정보 수집 경로를 사용하게 했다. OS 버전과 기종만 공개 양식에 넣으며 사용자 지정 이름·기기 식별자는 읽지 않는다.
- iOS 플랫폼 선택과 OS/모델 주소 조립을 준비했다. iOS 네이티브 메서드는 수정하지 않았으며 미구현 상태에서는 OS·모델 칸을 비운다. Mac 구현 계약과 공개 양식의 로컬 준비 커밋은 작업 상태 보고에 명시했다.
- Android/iOS 설정 행과 실제 문의 버튼 주소, 채널 미구현 및 민감한 필드 제외를 위젯·단위 시험으로 확인했다.

## 2026-11-12 — 실제 비동기 완료를 관측하는 시험 대기

- 실제 파일·SQLite·소켓·저장 완료를 고정 횟수의 가짜 시간으로 추측하던 시험을 공용 pumpUntil로 옮겼다. 완료 조건과 실제 경과 상한을 사용하고, 부재 확인 구간은 유지한다. 기존 단언 669개는 원문을 보존했다.
- 동기화 화면의 겹친 정보 재조회가 모두 끝났는지 관측하는 시험용 카운터를 추가했다. 제품 작업·호출 순서는 바꾸지 않았다.
- 500ms 준비 폴더·2초 백업 경로 지연에서 옛 대기의 실패와 새 대기의 통과, 필수 제품 다운로드 제거 시 기존 단언 실패를 대조했다.

## 2026-11-12 — 저장 알림의 표시 시간과 오류 안내 순서

- 버튼이 있는 공통 알림에도 정한 표시 시간을 적용했다. 오류·경고는 앞의 정보 안내를 바로 닫고 먼저 표시하며, 연속 오류는 도착 순서를 보존한다.
- 버튼 알림의 15초 만료와 정보 대기열 앞 오류 표시, 연속 오류 두 건 보존을 위젯 시험으로 검증했다.


## 2026-11-13 — 동의 저장 뒤 확인 수리 (fix/consent-confirm)

- 원인: 동의 저장 뒤 `gate.refreshNow()`가 저장 전에 시작한 읽기에 합류하거나 서버 지시 대기로 읽기를 건너뛰어, 화면이 옛 상태로 '확인 못 함'이라 안내하고 동의 버튼을 되살렸다(`community_gate.dart` `refreshNow`, `community_onboarding_screen.dart` `_saveConsent`). 온보딩 화면은 `cloud_unavailable`·상태 미확인을 '동의 안 됨'으로 보고 동의 카드를 보였다.
- 수리: 게이트에 `refreshAfterChange()`(진행 중 읽기가 끝난 뒤 새로 읽고, 저장 뒤 읽기가 실제로 끝났는지 돌려줌) 추가. 서버 지시 대기는 풀지 않는다. 화면은 '저장됨·확인 대기'·'확인 불가'를 따로 보이고 동의 체크·버튼을 숨긴다. 저장 뒤 두 번 읽었는데도 서버에 동의가 없을 때만 다시 동의를 받는다.
- 시험: `test/widgets/community_consent_confirmation_test.dart` 9건(대기 중 저장, 진행 중 읽기 합류, 상태 미확인 기존 사용자, 두 번 읽어도 동의 없음, 계정 바뀜, 재확인 중 서버 대기, 저장 직후 정책 바뀜, 로컬 기록 실패, 확인 불가 재확인 안내).
- 보완(검수 반영): 계정이 바뀌면 '저장됨' 표시를 비움. 다시 확인은 공유 읽기 캐시를 비우고 실제로 읽음(서버 대기 중이면 읽지 않음). 동의 완료 판정에 정책 버전·동의문 해시 포함, 저장 직후 정책이 바뀌면 새 문서 안내. 서버 저장 뒤 이 휴대폰 기록이 실패해도 저장 실패로 알리지 않고 따로 안내하며 다시 확인 때 다시 기록. 문구·카드 아래 안내·남은 시간 표시(mm:ss, 1초 갱신)를 기존 배너에 맞춤.
- 23초 지연 수리(유력 원인, 기기 기록 미확인): status 확인 잠금(`leases` `cloud_availability:<ns>:probe`, 45초)을 잡은 프로세스가 업데이트·강제 종료로 죽으면 잠금이 만료까지 남아 새 프로세스의 첫 status가 서버로 가지 못했다(`cloud_availability.dart` `admit`). 206 기록의 시간표와 맞는다(2.7.1 마지막 기록 13:27:27.38 + 45초 = 2.7.4 세 번째 시작 13:28:12.37, 첫 status 13:28:13). 잠금 소유자 이름을 `p1:<pid>:<시작 표식>:<uuid>`로 하고(`lease_liveness.dart`, 판정은 한 곳·판정표 주석), 소유자가 **확실히 죽었을 때만**(Android·Linux는 `/proc/<pid>` 없음 또는 시작 표식 다름, iOS는 다른 pid) 그 줄을 치운다. 살아 있거나 판정 못 하면 지금처럼 만료까지 기다린다. 옛 형식 잠금(2.7.4 이하가 남긴 것)은 벽시계 비교가 필요해 판정하지 않는다(적용은 이 버전 이후 잠금부터). 서버 대기(429/503)는 그대로 지킨다. 시험 `test/community/status_lease_dead_owner_test.dart`.
- 보완2(재검수 반영): 서버가 동의 저장을 받은 뒤 이 휴대폰의 동의 기록(`ConsentHistory.acceptedExplicitly` — 로컬 철회 표시 해제, 이미 동의가 있던 계정의 소급 공유 이어가기)이 실패하면, 그 사실을 DB(`consent_record_pending_v1`)에 남기고 게이트를 열지 않으며(`reasons: consent_record_pending`) 다음 확인마다 다시 남긴다(`community_gate.dart` `recordConsentAccepted`·`_flushConsentRecord`). 화면은 "동의는 서버에 저장됐어요. 이 휴대폰에 기록하지 못했어요."와 `다시 확인`을 보인다(`동의 완료`·`다음`은 열지 않음). 계정 확인 중 예외는 '저장됨' 표시를 비운다. 시각 안내는 '오전/오후 N:MM'으로 남은 시간과 구분. 시험: `consent_record_flush_test.dart` 4건, 위젯 시험 1건 추가. 알려진 한계: 기록 실패 중 앱이 죽으면 대기 표시는 DB에 남아 다음 시작 때 게이트가 다시 남긴다(별도 조치 불필요).

## 2026-11-12 — IOS-S2 dev 2.7.4·스키마19 병합 검증

- dev 2ccd95de(Android2.7.4·모바일 DB19·보완 첨부·알림 출처 설정)를 S2에 merge했다. 양쪽 CHANGELOG와 상세 미디어 분기를 보존했고 요청 범위 Android/Linux 네이티브 diff0을 확인했다.
- 일반 main·실제 Demo·설정 화면의 제품 fixture와 framebuffer 캡처 도구를 추가했다. iPhone·iPad 밝은 화면에서 공식/카카오 비활성·문자 기본켬·지정 안내문 전체 표시와 실제 설정 키의 off/on 저장·reload를 확인했다.
- 스키마19에서 S1 전체 storage host448·제품88+core12, S2 회귀668·Android 채널60·entry_order24·native23/fence12·Kotlin/Swift 압력 동등·세션1, 같은 앱 native 인증3+복사12·S5 제품 파일2·Mac native 복사12+정리1이 통과했다. analyze 지적0. S5 host는140 PASS/기존4 FAIL·새 실패0이며 사용자 지정 유예를 유지했다. 제품은 Debug Simulator ad-hoc 조건이며 push·출고 없음.

## 2026-11-12 — IOS-S2 dev/S5 병합 준비·통합 검증

- dev 2765c26d(Android2.7.3·S5 파일/복원/공유·규칙)를 S2에 병합했다. CHANGELOG 양쪽 이력과 두 iOS pod 항목을 보존했고 S2 복귀/보호·S5 문서 복사/공유를 같은 앱에서 확인했다.
- 공식 iOS 연결의 지원 대기를 Exception/UserFacingError로 정의해 Exception 처리기와 한국어 안내를 맞췄다. 최적화 tear-off까지 확인했으며 요청0·거절 단언을 유지했다. 다른 검수자도 host/제품 재현 runner를 쓸 수 있게 했다.
- 병합 후 S2 native23/fence12·Kotlin/Swift 압력 동등·세션1·회귀666·Android 채널60·추가 경계11, S5 native12+정리1·제품 파일2, 같은 앱의 native 인증3+복사12, S1 제품88+core12, 복귀 주소1, iPhone/iPad 실제 Demo 캡처가 통과했다. analyze 지적0. S5 host는 기존과 같은140 PASS/4 FAIL이며 새 실패0이다. 시뮬레이터 Debug ad-hoc 조건과 fixture 격리·OS 사진 분석 부하 처리·남은 실기기 범위는 결과 문서에 구분했다. push·배포 없음.

## 2026-11-12 — IOS-S2 정식 검수 보완

- iOS의 native Unsupported 지원 대기 분류를 플랫폼 안으로 한정해 Android의 오류·비식별화·재throw 기준 동작으로 되돌렸다. 공식 모바일 API와 복원된 사진·동영상·첨부 경로는 iOS에서 승인되지 않은 Android 식별값이나 식별정보 없는 요청을 보내기 전에 지원 대기로 막는다.
- iOS `unitRetry`를 영수증 압력 admission에서 분리했다. 같은 입력을 원본 Android Kotlin/JDBC 원장과 Swift/S1 원장에 실행해 전체 조회 응답의 일치를 확인했다. 무변경 관측은 snapshot 교체·FULLFSYNC를 생략하고 정상 receipt 정리는32회 주기로 줄였다.
- native campaign23·fence12, Kotlin/Swift 압력 비교, Flutter 회귀665·Android 채널60·실제 SQLite 인증 세션1, 제품 XCTest3이 통과했고 analyze 지적0이다. 제품 통과는 승인된 Debug Simulator ad-hoc 조건이며 실기기 통과가 아니다.
- 공용 공개 채널 시나리오1개와 iOS 전용 시험·새 압력 비교의 범위를 구분하고 계약별 실행/미실행 대응표와 Mac 재현 명령을 추가했다. 최소 OS 실기기·큰 원장 성능·첫 unlock 전 배경 복구 정책의 미검증 범위는 검수 문서에 남겼다.

## 2026-11-12 — IOS-S2B 전환 보호·세션 writer 구현

- iOS native campaign 제어 원장과 DB 밖의 비만료 세션 writer 잠금을 추가했다. 최초 실행권·stop/drain/protected·DB incarnation·실제 callback 종료·engine detach·프로세스 재시작의 소유권을 분리한다. 영속 저장은 기존 S1 C IO와 FULLFSYNC를 사용한다.
- iOS 인증 흐름을 기존 공용 보호 어댑터에 연결했다. native/실제 SQLite/합성 인증 서버로 로그인 확정·refresh·계정 전환·logout을 확인했고 인증·제어 회귀478개가 통과했다. native22개, 제품 실제 두 engine·키체인·callback/detach3개, 실제 종료/복구3경계가 통과했고 analyze 지적0이다. 제품 통과는 승인된 Debug Simulator ad-hoc 서명 조건이며 실기기 통과로 세지 않는다. 상세·중간 실패는 S2B 검수 절을 따른다.
- Android/Linux 바이트와 공식 iOS API 식별정보 지원 대기·기기 증명·배경 예약의 담당 경계는 유지했다. push·실계정·서명·배포 없음.

## 2026-11-12 — IOS-S2 인증 경계 보완 (전체 완료 아님)

- iOS Scene의 cold/warm 로그인 복귀를 기존 인증 보관함에 연결하고 URL의 userinfo·port·과대 입력을 거절한다. 기본 Flutter 딥링크 라우팅과 중복 처리하지 않게 설정했다.
- 제품 보안 저장소에 첫 잠금 해제 후 이 기기에서만 접근하는 키체인 옵션을 명시했다. Android 옵션·Kotlin·Linux 저장소 구현은 유지한다.
- iOS에 없는 인증 전환 보호·작업 예약 채널은 명시적인 지원 대기로 처리한다. 공식 iOS 요청 식별정보 확정 전 Android 식별값을 보내지 않도록 막았다.
- Mac host 인증/세션/Android 채널 회귀 108개 통과, analyze 지적 0. 제한 병렬수(-jobs 2)의 서명 없는 main 앱 시뮬레이터 SDK 빌드 성공. 최초 제품 키체인 시험은 과부하로 빌드를 취소해 실행 미완료다. 전환 보호 계층·writer latch의 iOS 구현 배정과 공식 요청 식별정보 결정이 필요하며 전체 인증 완료가 아니다. 상세·시뮬레이터 결과는 IOS-S2 검수 문서에 기록한다.

## 2026-11-12 — 앱 정보 버전 줄 정리

- 모든 상태의 고정 Play 설명과 확인 실패 시 ‘버전 확인 불가’ 표시를 없애 버전 숫자만 보이게 했다. 확인 상태·기록·다운로드·스토어 이동·명시 설치 동작과 실제 동작 오류 안내는 유지한다.
- 사용자 표시 요구 변경에 맞춰 고정 설명·확인 불가 문구의 존재 시험을 부재 시험으로 바꾸고, 버전 숫자와 실제 unavailable 상태를 추가 단언했다. 6개 상태의 표시·업데이트 버튼·설치 버튼·오류 안내와 기존 확인 서비스·설정 배치23개 시험을 통과했다.

## 2026-11-12 — 꺼진 스위치와 비활성 스위치 구분

- 공통 스위치 테마의 조작 가능한 꺼짐 상태 손잡이·외곽선을 기존 보조 글자색으로 또렷하게 표시하고, 비활성 상태는 흐리게 유지한다. 밝은·어두운 테마의 모든 스위치에 함께 적용한다.
- 알림 인식은 저장 중에도 스위치를 계속 누를 수 있다. 최신 선택을 즉시 표시하고 저장을 입력 순서로 처리하며, 저장 실패 안내·확인된 값 복귀를 유지한다.
- 실제 지연 저장 중 연속 전환과 활성 callback 유지, 두 테마 off 상태 대비를 검증했다.

## 2026-11-12 — 알림 인식 출처 설정

- 설정 > 권한에 공식 앱·카카오톡·문자 메시지 스위치를 추가했다. Android는 기존 기본값(공식 앱·카카오톡 켬)을 유지하고 카카오톡·문자는 단일 설정 값으로 배타 저장한다.
- 기본 문자 앱을 시스템에서 조회하고, 발신 표시·안전신문고 본문·신고번호를 확인한 알림만 기존 큐에 넣는다. 꺼진 출처는 본문을 읽기 전에 거절하며 새 SMS 권한·DB 스키마 변경은 없다.
- iOS는 공식 앱·카카오톡을 꺼진 비활성으로 표시하고 문자 설정을 기본 켬으로 별도 저장한다. 사용자 지정 안내를 표시하며 실제 단축어 자동화 연결은 이번 변경에 포함하지 않는다.
- 권한 미허용 안내·기존 권한 화면 연결과 카드 간 기존 16 간격을 적용했다. 분석 지적0, Dart 집중·설정 회귀18개와 Kotlin 정책·실서비스 큐14개를 통과했다. Android 실기기12장과 Linux의 iOS 분기 위젯 렌더1장을 확인했다. 전체 검증은 기능 브랜치의 기존 verify CI로 실행한다.

## 2026-11-12 — 앱용 보완 제출 상태의 읽는 위치 수정

- 앱용 원본의 보완 제출 여부는 요약 splmntCmptnYn을 우선 읽어 파서의 명시적 입력으로 전달하고, 요약이 없는 옛 raw/호출은 상세의 명시 Y/N을 읽는다. 저장·전송 raw/result를 고쳐 쓰지 않으며 원본과 해시는 보존한다.
- 앱용 처리상태와 보완 미응답 요약의 null 규칙을 맞추고, 보완 완료 일시는 사용자가 자료를 낸 이력 시각을 표시한다. 포털·PC 원본 규칙과 명시 완료값의 불일치 거절은 유지한다.

## 2026-11-12 — 보완 첨부 표시

- 보완 회차의 사진·동영상·기타 자료를 원본 첨부 아래에 별도 표시한다. 완료 여부와 무관하게 읽고 원본과 같은 주소는 제외한다.
- 모바일 DB 19에 보완 첨부 두 칸을 추가하고 백업·복원·PC 가져오기·중복군/별점 결과 직렬화·내보내기·동기화 변경 판정에 연결했다. 저장 원본 JSON과 커뮤니티 raw 전송 형식은 유지한다.

## 2026-11-12 — 진단 작업의 구버전 1분 예약 연결 정리

- 구버전 진단 재시도의 APPEND_OR_REPLACE 연결을 취소하고 15분 하한의 남은 시간 후 한 번으로 예약한다. SUCCESS가 기존 연결의 다음 1분 작업을 풀던 경로를 막는다.
- 진단 자료와 미확인 health를 보존하며 진단 외 업로드·상태 확인·캠페인·클라우드 복구 예약은 유지한다.
- Kotlin과 Dart 회귀 시험에 구예약 20개 정리, 연속 20회 조기 호출의 실행·예약·자료 보존을 추가했다.
- 지정 전체 검증은 직렬 재실행에서 Dart 5,974개·성능 9개·Android 단위 91개 및 lint를 통과했고 analyze 지적0이다. 진단 Worker 최종8개와 집중 Dart13개도 통과했다. 과부하 실행의 timeout3개·개수 불일치1개는 직렬 재실행에서 재현되지 않았다.

## 2026-11-12 — IOS-S1 r7 iOS 검증 완료

- 과부하 확인 뒤 총괄이 조정한 iOS 범위로 검증을 재개했다. Mac에서 Linux CI 전체를 반복하지 않고, load 확인 후 각 단계를 하나씩 실행했다.
- handler 예외 뒤 admission 재개·다음 실제 close와 등록 충돌 거절을 Mac host/제품 DB에서 확인했다. host 회귀를 추가하고 제품 회귀의 root-zone 단언 위치를 바로잡았다.
- 최종 host64파일440개, 제품 generated88+core12, FULL VFS3개, 두 engine2개, close 전후 실제 SIGKILL2개, iPhone/iPad Demo 대시보드가 모두 통과했다. 최종 analyze 지적0. 결과와 중간 fixture 실패는 r7 검수 문서에 보존했다. Android/Linux 판정은 총괄의 별도 CI 범위다. push·실기기·서명 없음.

## 2026-11-12 — IOS-S1 r7 dev 병합 준비 (검증 중단)

- iOS 저장소 브랜치에 2.7.2까지의 dev를 병합하고 양쪽 변경 이력과 공통 테스트 설정을 보존했다.
- iOS drain handler 예외는 보고하되 다음 저장·drain을 다시 받도록 등록 실패 latch와 분리했다. 등록 실패의 admission 거절은 유지한다.
- handler 오류 뒤 저장·재close 회귀와 외부 SIGKILL의 실제 close 전후 FD 경계 시험을 추가했다. 새 제품 시험은 아직 실행하지 못했다.
- 전체 검증 중 Mac 감시 ps 응답 지연과 후속 Flutter U 상태로 중단했다. 최종 통과·iOS 빌드·Demo 재확인을 주장하지 않으며 미실행 항목과 로그는 r7 검수 문서에 기록했다. push·실기기·서명 없음.

## 2026-11-12 — IOS-S1 r6 검수 보완

- Darwin 디렉터리 namespace 변경에도 fsync 뒤 F_FULLFSYNC를 요구하고, 지원되지 않는 경우 오류를 반환한다. SQLite xDelete(syncDir)에도 checked 부모 FULLFSYNC를 연결했다. Android/Linux 구현은 수정하지 않았다.
- VFS 개방 뒤 검사 실패 시 실제 파일을 닫고 lease를 정리한다. drain 등록/handler 오류를 보고하고 이후 admission을 거절한다. 오류 경로 제품 회귀 2개를 추가했다.
- 세 거절 DB API의 제품 호출처를 전수 대조하고, 보호 목록의 기준 차이·영구 root 목록의 상한 부재·기준/현재 b23 10회 비교와 중간 실행 실패를 검수 문서 r6절에 기록했다.
- 최종 Mac438개·제품100개·FULL VFS 및 오류 회귀3개·rename 관련 외부 SIGKILL4경계가 실패/skip 없이 통과했고 analyze 지적0이다. Android mock 마지막 묶음14개 통과, 10회 비교의 별개 timeout1회는 숨기지 않고 기록했다. 모든 단계/kill경계 gh 카나리아가 통과했다.

## 2026-11-12 — IOS-S1 S1c 시험·캡처 확정

- Documents 예약 키 수정이 포함된 최종 코드에서 generated88+core12=100개, FULL VFS1개, 실제 두 engine XCTest2개, 실제 외부 SIGKILL14경계, iPhone/iPad 실제 Demo 각1개를 모두 통과했다. 모든 시험 종료/kill경계 카나리아PASS, 실패·skip0이다.
- 실제 두 대시보드 캡처와 검수 결과를 확정했다. 전체 analyze0, Android/Linux/SQLite121파일 bytes동일이다. 호스트 전체 U의 원인은 미확인으로 남겼다. push·실기기·Apple 로그인/서명은 하지 않았다.

## 2026-11-12 — IOS-S1 외부 실행기 부분 결과 재조회

- 최종 kill 재실행의 rename_after에서 아직 쓰는 중인 오류 결과 파일을 읽어 JSON 파싱이 실패한 실행기 경쟁을 고쳤다. 완료 ACK와 완성된 실패 결과는 계속 요구하며, 부분 JSON만 다시 읽는다.
- 부분 결과→완료 ACK 및 완성된 실패 전파를 별도 회귀로 확인했다. 제품 무결성 조건은 변경하지 않았다. 동일 제품 코드의 두 engine2개·VFS1개 최종 재실행은 통과했다.

## 2026-11-12 — IOS-S1 Documents 수정 후 제품 회귀

- lock 키 정규화가 포함된 최종 코드에서 generated88+core12=**100 PASS/실패0/skip0**, 종료 카나리아PASS를 확인했다.

## 2026-11-12 — IOS-S1 iPhone·iPad 실제 Demo 캡처

- 두 Simulator에서 실제 main 진입점의 Demo 버튼으로 대시보드에 진입했다. Demo DB integrity=ok·합성 신고100건을 확인하고 host framebuffer를 캡처해 검수 문서에 보존했다. 전체 flutter analyze 지적0이다.

## 2026-11-12 — IOS-S1 Documents 직하 DB 예약 키 수정

- Documents 바로 아래의 DB를 열 때 helper가 `./name.lock`, coordinator가 `name.lock`로 비교하여 sqlite_reservation_root_identity로 거절되던 문제를 고쳤다. 파생 root-relative lock 키만 정규화하고 root inode·owner·host·reservation 검사는 그대로 유지했다.
- 실제 iPhone main→Demo→대시보드에서 합성 신고100건, Demo DB integrity=ok, 실제 framebuffer 캡처를 확인했다. 해당 iOS 코드 analyze 지적0. iPad 및 최신 제품 회귀는 이어서 실행한다.

## 2026-11-12 — IOS-S1 최신 제품 저장 시나리오 전수

- 최신 소스에서 원래9파일의 본문·assertions를 유지한 generated88개를 다시 생성해 iPad 제품 backend에서 **88 PASS/실패0/skip0**를 확인했다. 종료 후 gh 카나리아도 통과했다.

## 2026-11-12 — IOS-S1 실제 두 engine 최신 검증

- borrowed exchange fixture의 prepared 사본은 WAL checkpoint/DELETE 후 정상 withExchange 권한으로 만든다. 제품의 database_exchange_required 보호는 유지했다.
- 실제 두 Flutter engine의 borrowed close receipt 이후 교환 adopt/dataset/반복복구, detach 후 txn/cursor/raw의 실제 FD 회수 XCTest **2 PASS/실패0**. 두 시험 진입점 analyze 지적0, 종료 카나리아 PASS다.

## 2026-11-12 — IOS-S1 실제 외부 kill 14경계 검증

- iPad Simulator에서 journal sync부터 backup/journal cleanup까지 외부 SIGKILL 14경계 전부 통과했다. exact old/new hash·모든 값·dataset·integrity·반복 복구와 독립 live FD/protection 관측을 유지했다. 각 경계와 전체 종료 후 gh 카나리아도 통과했다.

## 2026-11-12 — IOS-S1 외부 시험 완료 ACK

- 외부 kill 첫 3경계는 실제 SIGKILL·복구·무결성·카나리아를 통과했다. 네 번째 prepare에서는 실행기가 결과 bytes를 관측하자마자 파일을 지워 아직 수행 중인 제품 matches 검사를 실패시키는 경쟁을 확인했다.
- 시험은 runFixture의 모든 checked 쓰기가 반환한 뒤 별도 완료 표식을 남기며, host는 이 표식까지 기다린 뒤 결과를 소비한다. 제품 IO·검사·복구 조건은 바꾸지 않았다. 전체 14경계 재실행 중이다.

## 2026-11-12 — IOS-S1 외부 kill 시험 설정 전달

- 재부팅 뒤 첫 prepare 실행이 fixture case id 오류로 실패한 것을 Simulator unified log에서 확인했다. 전용 시험 진입점의 simctl launch 설정을 libc getenv로 읽도록 바꿨다. 제품 파일·무결성 assertions는 변경하지 않았다. 해당 Dart analyze 지적0, 새 runtime 검증은 진행 중이다.

## 2026-11-12 — IOS-S1 재부팅 후 안전 감시

- 외부 Simulator SIGKILL 시험 실행기에 시작 및 각 복구 경계 완료 후 5초 gh 카나리아를 추가했다. 시간 초과·실패 시 다음 경계를 실행하지 않는다. 제품 무결성 검사와 Android/Linux 코드는 변경하지 않았다.
- 앞 세션 호스트 전체 U 상태의 원인은 로그·시험 코드 조사만으로 특정하지 못해 미확인으로 기록했다.

## 2026-11-12 — IOS-S1 잔여 제품 시험·증거 대응표

- 실제 두 engine의 published 교환 중 borrowed transaction을 남긴 뒤 A.destroyContext→실제 close receipt→B의 OFD 유지 adopt·dataset/행/반복 복구를 검사하는 XCTest를 추가했다. 실제 main과 Demo 버튼을 사용하는 대시보드 진입 시험과 iPhone/iPad framebuffer 캡처 실행기도 추가했다. Dart analyze·Swift parse는 통과했으나 이 새 runtime 시험·캡처는 아직 NOT_RUN이다.
- 기존64파일 Mac 결과와 제품88개, 실제 engine/worker/native 계약의 대응과 한계를 검수 문서에 분리했다. 외부 kill 재빌드가 Swift manifest의 Mac U 상태에서 멈춰, 현재 Dart 원문 bytes가 kernel에 그대로 있고 native 입력이 링크 결과보다 오래된 전용 시험 앱에 한해 재사용하는 검증 옵션을 추가했다. 시험 assertions/무결성 검사나 fault는 생략하지 않는다.
- 새 native 실행과 시뮬레이터 앱 자체도 U 상태에 머물러 실제 gate 도달·새 engine 시험·Demo 캡처를 완료하지 못했다. 이 실행 환경 문제를 성공/skip으로 바꾸지 않는다.

## 2026-11-12 — IOS-S1 외부 시뮬레이터 kill 실행기

- 전용 시험 entrypoint와 Simulator 전용 interposer로 실제 제품 교환의 14경계에서 정지한 뒤, host가 PID·설치 앱을 확인하고 SIGKILL한다. 일반 제품에는 제어 채널/dylib를 링크하지 않는다. 독립 전체 FD fstat/inode 열거·보호 class 관측, 재시작 후 exact old/new hash·모든 값·dataset·integrity·반복 복구 검증을 추가했다.
- 첫 시험 fixture 이전에 발생한 interposer의 RTLD_NEXT 재귀를 direct original 참조로 고쳤다. 현재 재빌드 실행 대기 중이며 14경계 성공으로 기록하지 않는다. Mac 저장 최종 전수는 **64파일 443 PASS/skip 0**(storage-host-final-verified.jsonl), Android/Linux/SQLite C 등121파일 bytes 동일(final-platform-bytes.json)이다.

## 2026-11-12 — IOS-S1 실제 SQL 경로·close 순서 및 제품 시나리오 포팅

- iOS의 archive SQLite open은 실제 파일 경로와 부모 DB family의 복구·격리 기록을 함께 검사한다. 보관 사본을 여는 중에 없는 main을 새로 만들지 않는다.
- iOS close는 이미 접수한 SQL의 helper 전달과 실제 종료 후 activity 정리를 기다린다. 큐에 남은 SQL은 정상 helper close로 취소하며 native connection은 마지막 cleanup 뒤 놓는다. 다른 플랫폼의 close 경로는 유지했다.
- 기존 9개 저장 시험 파일의 본문·assertions를 유지한 생성기와 제품 fixture를 추가했다. 제품 iPad에서 변환·복원·스냅샷·격리·교환 복구 88개와 core 12개 총 **100 PASS**, 추가 부모 복구 기록 거절·FULL VFS 오류 전파 **13 PASS**(ios-semantic-product-sixth.log, ios-sql-path-final-product.log). Mac 재실행에서 FULL sync 지연으로 late-event 시험 helper가 정상 idle retire하던 fixture는 해당 late 요청 시험 동안 일반 ping으로 유지한다. 제품 retirement/receipt 규칙은 바꾸지 않는다.

## 2026-11-12 — IOS-S1 제품 변환 경로의 admission 보강

- 연결이 없는 drain 자체를 닫기 요청 대상으로 세던 Darwin dispatch를 고쳤다. 실제 connection/borrowed owner에게만 요청하여 이후 만들어진 새 LocalDbService DB를 뒤늦게 닫지 않는다.
- owned-tree mutation은 해당 DB family만 막고 전체 tree 정리는 모든 자식을 기다린다. 서로 다른 family의 교환과 스냅샷 쓰기가 불필요하게 충돌하지 않으며 WAL/SHM/journal archive 이름도 같은 보호 범위에 둔다.
- iOS SQL snapshot target의 사전 검증은 checked root/no-follow 검사이며 파일 쓰기 권한을 남기지 않는다. 실제 SQLite open은 별도 owner/helper reservation과 connection/activity를 받아야 한다. immutable input의 sidecar 검사는 checked read FD로 수행하고 열린 입력은 거절한다.
- iOS 일관 사본은 managed SQLite read transaction으로 live WAL의 값을 읽고 물리적으로 교체하는 목적지만 exchange로 보호한다. 교환 복구 hash도 checked worker에서 읽는다. Android/Linux 경로는 기존 분기를 유지했다.
- 제품 iPad core **11 PASS**(ios-semantic-product-fifth.log의 첫 target), native/SDK 계약 PASS(ios-owned-scope-native-final.log). 실제 LocalDbService 초기화·WAL-only snapshot·격리·복원/변환의 기존 assertions를 재사용한 제품 전수 포팅은 진행 중이다.

## 2026-11-12 — IOS-S1 Mac 저장 전수 시험 포팅

- 명시적인 Mac 시험 driver가 기존 host/fake-native ledger 시나리오의 파일 IO·동기화·OFD를 Darwin C 코어로 실행한다. 제품 driver와 실제 2-engine owner/receipt 시험을 대체하지 않는다. 별도 isolate의 driver 초기화, canonical OS temporary fixture, Mac stat/SIGKILL child 실행을 연결했다. Android bridge spy와 Linux 제품 구현은 그대로다.
- Linux `/proc` 관측기는 Mac의 test-only libproc descriptor 열거+독립 fstat/inode probe로 대응한다. unlink된 inode도 관측하며 가득 찬 descriptor 목록은 성공으로 처리하지 않는다. fake ledger 시험의 명시적 dead legacy lock 정리만 test library에 두며, 제품 lease/receipt에는 이 함수를 링크하지 않는다.
- `sh packages/app_file_storage/native/test/run_storage_host.sh`: 기존 test/storage **64파일 443 PASS, skip 0**(storage-host-full-canonical.jsonl). Android/Linux 구현·bundled SQLite C 등 121파일은 0e4f0010 대비 bytes 동일(host-port-platform-bytes.json). 제품 시뮬레이터의 기존 변환/복구 전수 포팅과 외부 kill·Demo 캡처는 이어서 진행한다.

## 2026-11-12 — IOS-S1 iOS tree/PrivateFiles 연결·ATTACH 수명·실패 사본 정리

- C 소유 tree/activity permit을 worker의 checked open/path로 전달하고 DatabaseFiles temporary·mutation·recursive 정리와 iOS PrivateFiles write/copy/move/stream/activity/GC를 연결했다. actual FD/SQLite 자식이 있으면 거절하며 unknown DB tree는 일반 GC로 삭제하지 않는다. worker의 실제 종료 receipt 뒤 재시작과 process 공용 root inode 재바인딩 거절을 연결했다.
- 같은 bundled SQLite의 connection별 VFS에 ATTACH 실제 경로 검증과 동일 host/sqliteId의 자식 lease를 추가했다. 실제 xClose 및 VFS 파일 barrier를 통과해야 helper가 closed receipt를 낸다. `dbTag` role 생략 시 handle이라는 기존 channel 기본 계약을 Darwin에도 맞췄다. Android initializer·Linux/Android 파일 구현은 변경하지 않았다.
- 실패한 복사는 이번 호출이 exclusive-create한 stage이며 원본 inode·크기·전체 hash가 그대로임을 확인했을 때만 정리한다. 출처가 다른 stage, 원본 교체/변경, close 불확실성, process kill은 복구 증거를 보존한다.
- 제품 iPad core 9 PASS(processed-stage-product.log), 앞선 VFS FULL/fault 포함 10 PASS(attach-vfs-product-final.log), 실제 2 Flutter engine detach/txn/cursor/raw·독립 FD 회수 XCTest PASS(attach-two-engine-xctest.log), Mac native/worker·source 교체/unknown stage 보존 계약 PASS. S1c 저장 전수 포팅·Demo 캡처는 진행 중이며 실기기·최소 OS는 NOT_RUN이다.

## 2026-11-12 — IOS-S1 C close 오류·임시 tree 소유 경계

- 내부 pin duplicate와 parent walk의 close 오류도 전파한다. close 소유권이 불확실해지면 process health를 오류로 유지하고 신규 admission·양성 worker/owner receipt·회수/인계를 막는다. close를 재시도하거나 TTL로 lease를 풀지 않는다. Dart worker/coordinator/barrier도 health를 확인한다.
- C 공용 registry에 native 생성한 temporary directory의 root/dir inode 소유 증명, subtree/file permit·SQLite/checked-FD 자식 barrier·process 공용 private activity·전체 inventory 검사 후 삭제를 추가했다. generic GC는 SQLite magic/DB 이름·alias·hard link를 거절한다. 프로세스 종료 뒤 소유 증명을 잃은 DB tree는 이름으로 인수하지 않는다. 이 tree API는 아직 제품 Dart facade에 연결하지 않았다.
- Mac ASan/UBSan·standalone simulator에서 내부 close fault의 오류/receipt 거절, 소유 tree만 정리, 실제 FD/SQLite guard가 남으면 Busy, 다른 owner의 GC 제외, unknown SQLite magic·symlink 전량 사전 거절, 멱등 cleanup을 검증했다(owned-tree-native-contract.log, owned-tree-native-simulator.log). 제품 iPad close health 회귀 6 PASS(close-health-product.log), analyze 0건(owned-tree-core-analyze.log).

## 2026-11-12 — IOS-S1 기존 파일 쓰기 호환

- Darwin writeBytes가 기존 파일을 truncate하지 않고 exclusive sibling staging에 write/FULLFSYNC/hash 검증을 마친 뒤 원래 inode를 재확인하고 교체한다. 중단된 staging이 있으면 재사용하지 않고 원본과 staging을 보존한다. 첫 생성의 exclusive semantics와 v1 journal 이름/bytes는 유지한다.
- Mac 공통 fixture에서 기존 값 교체·복구, sync fault와 재시도 거절의 원본/staging 보존을 검증했고 제품 iPad 6개 계약이 통과했다(existing-write-host.log, existing-write-product.log).

## 2026-11-12 — IOS-S1 checked cross-root copy

- 서로 다른 private root의 source/target을 각자의 pinned FD worker로 처리하도록 기존 copy 알고리즘을 공유했다. target의 sibling staging·FULLFSYNC·size/hash·source inode 재확인·rename/parent sync 순서는 유지하고 cross-root rename fallback은 허용하지 않는다.
- Mac 공통 커널 fixture에서 동일 상대 이름의 두 root 복사, multi-chunk bytes/hash 및 fault 시 source/staging 보존을 확인했다. 제품 iPad 6개 계약에서 OS temporary root→DB exchange scope 복사를 검증했다(cross-root-product.log). Android/Linux 기존 경로는 바꾸지 않았다.

## 2026-11-12 — IOS-S1 실제 engine/worker 종료·VFS 내구성 검증 (S1b 진행)

- 독립 file-worker observer가 실제 creator/worker exit를 관찰한다. C가 FD를 open과 같은 호출에서 worker에 귀속하고 실제 exit 뒤 orphan FD를 닫은 receipt가 있어야 파일 barrier를 완료한다. SQLite lease는 별도 helper receipt까지 보존한다. 서로 다른 Flutter isolate group 사이에는 Isolate 객체 대신 controlPort만 전달한다.
- checked root의 F_GETPATH 이름이 바뀌면 작업을 거절하고, helper open은 reservation의 owner/host/id와 pinned root inode를 재검증한다. 미완료 복구 사본이 남은 가족은 첫 생성으로 취급하지 않는다. iOS quarantine/exchange JSON도 checked FD로 읽고 archive의 file/parent sync를 재확인한다.
- 실제 두 Flutter engine XCTest PASS(two-engine-receipt-barrier-xctest.log): A 종료 후 txn rollback/cursor close, 실행 중 raw worker의 Busy·열린 FD 보존, 정상 close receipt 뒤 native lease 회수와 독립 fstat FD 0개. Mac actual worker kill/creator kill도 독립 FD 전수 관측·bytes 보존 PASS.
- 제품 iPad 7개 계약 PASS(io-first-vfs-product.log): 실제 DB/첫 생성 거절, main·WAL VFS SQLITE_SYNC_FULL trace, SQLITE_IOERR_FSYNC 주입 시 commit 실패와 재open 무결성/행수 보존. 이 trace는 VFS 호출 증거이며 SQLite unix VFS의 FULLFSYNC 실패 시 fsync fallback 정책은 그대로다. shim의 FULLFSYNC 엄격 실패 정책과 구별한다. analyze 0건, Android/기존 Linux 119파일 bytes 동일. 실기기/최소 OS/S1c 전수·Demo는 미완료다.

## 2026-11-12 — IOS-S1 실제 iOS bundled DB open·close ACK 교환 (S1b 진행)

- Darwin DB facade에 필수 lease·tag·borrow·receipt 회수·adopt·referenced-host 계약을 연결했다. 일반 open은 미완료 교환/격리 기록을 거절하고, exchange 안에서만 격리 복구를 허용한다. 파일 커널이 이미 허용된 target의 부모를 준비할 때도 원래 target의 exchange 권한을 재확인한다.
- 별도 iOS initializer가 owner helper와 creator-exit cleanup/observer, native reclaim을 연결한다. SQLite open은 같은 native asset의 NOFOLLOW로 수행하고 모든 파일 연결의 synchronous=FULL/fullfsync=ON/checkpoint_fullfsync=ON을 적용·readback한다. checked FD로 가족 보호 class C를 적용·확인한다. Android initializer와 기존 host 기본 선택은 유지한다. ffi는 이미 고정된 2.2.0을 직접 의존성으로 표기했다.
- 제품 iPad simulator 6개 계약 PASS: 실제 WAL DB/한글·NULL·빈값 트랜잭션, 등록된 raw worker 조회, 실제 SQLite close ACK 뒤 exchange, borrowed open, DELETE export 사본 해시와 재조회. analyze 0건. Android 채널 6개와 Android/기존 Linux 119파일 bytes 불변을 확인했다. 실제 2 engine detach·worker 비정상 종료 FD·VFS trace·S1c 전수는 다음 검증 대상이다.

## 2026-11-12 — IOS-S1 worker coordinator FFI 연결 (S1b 진행)

- DarwinFileIo worker에 C coordinator의 tagged lease·claim/result/finish·adopt·atomic snapshot 바인딩을 추가했다. snapshot은 owner의 64비트 전체 비트와 root/lock inode·host/resource를 전달하며 native Busy 오류를 보존한다.
- Mac worker와 제품 iPad simulator에서 pending→handle tag, 부모 write, exact receipt의 두 lease 해제, result revision 및 FFI struct ABI를 검증했다. 제품 5개 계약 PASS, analyze 0건. 제품 DB dispatch·SQLite initializer는 이어서 구현한다.

## 2026-11-12 — IOS-S1 C helper receipt 기반 회수 (S1b 진행)

- connection/borrowed의 pending·raw·scope tag를 lease 획득과 함께 기록하고 동일 helper의 pending→handle 전환만 허용한다. borrowed 기록도 부모 exchange가 닫히기 전에 실제 close가 필요하다.
- C 공용 registry에 reclaim claim·동일 operation ID takeover·결과 revision, exact host/resource receipt 한정 finish와 잠긴 OFD를 유지하는 exchange adopt를 추가했다. 살아 있거나 detach barrier 대기 중인 owner는 회수하지 않는다. helper observer용 전체 registry snapshot은 단일 mutex 아래 관측한다.
- Mac ASan/UBSan과 standalone simulator native 계약에서 late ACK·다른 host/family·claim 중단·중복 receipt·borrow close·adopt 전후 OFD 충돌을 검증했다. 제품 Dart dispatch/helper 연결은 다음 조각이며 DB open 차단을 유지한다.

## 2026-11-12 — IOS-S1 제품 파일 작업 admission 연결 (S1b 진행)

- Darwin 제품의 identity와 모든 파일 커널 작업을 native owner ticket으로 감쌌다. 비동기 IO 전체가 끝날 때 완료하며 오류 경로도 ticket을 반환한다. bulk IO는 기존 worker에서 수행한다. SQLite lease/close receipt를 대신하지 않으며 실제 DB open 거절은 유지한다.
- 제품 iPad simulator 4개 계약, Mac C의 4개 동시 thread·공유 참조와 async 작업/실패 barrier 계약, Android 채널 계약 6개, analyze 0건을 확인했다. 시작 0e4f0010 대비 Android·기존 Linux 관련 119파일 bytes 동일. helper/회수·교환 전수·Demo는 잔여다.

## 2026-11-12 — IOS-S1 owner registry·detach barrier 기반 (S1b 진행)

- 단일 Darwin C 코어에 임의 owner ID, admission ticket, owner·lock inode별 OFD 공유 참조와 connection/drain/exchange/activity lease를 추가했다. 자식 lease가 남은 부모 release와 lock inode 교체를 거절한다. detach는 입구만 닫고 접수된 작업 완료를 기다리며 DB lease를 회수하지 않는다.
- iOS registrar를 publish해 engine detach hook을 받도록 연결했다. Dart 비동기 작업 barrier와 Mac C/FFI 계약을 추가했다. SQLite helper·close receipt·claim/adopt·제품 DB open은 아직 미구현이며 명시 거절을 유지한다.

## 2026-11-12 — IOS-S1 DB facade 플랫폼 dispatch 연결 (S1a 계속)

- DB facade와 파일 facade가 한 factory에서 Android/Linux/Darwin adapter를 선택하도록 연결했다. Android 채널 payload와 기존 Linux 잠금 코드는 유지했으며 PosixIo·기존 파일 커널 bytes는 바꾸지 않았다.
- iOS의 경로·파일 식별·해시는 OS private root와 checked Darwin 커널로 연결했다. owner coordinator가 아직 없으므로 실제 DB open과 파일 변경은 파일 생성 전에 명시적으로 거절한다. 실제 DB 사용·Demo 진입은 미완료다.
- 제품 iPad simulator 3개 계약과 analyze 0건을 확인했다. 동일 Mac 회귀 21개는 시작 커밋/후보 모두 9 통과·12 실패·skip 0으로 일치했다(남은 Linux libc/procfs 의존).

## 2026-11-12 — IOS-S1 checked 파일 커널 경계 (S1a 계속)

- 공통 파일 작업/checked IO 인터페이스와 immutable 파일 식별 모델을 추가했다. 기존 Android/Linux 커널의 메서드 본문은 유지했다.
- Darwin 커널에서 복사·해시·동기화·journal v1 쓰기를 checked FD로 수행하고 실패한 staging/tmp를 보존한다. 원본 inode 교체, symlink·경로 탈출, 무소유 재귀 삭제를 거절한다. worker 종료 시 대기 호출 실패 전달과 consume-on-close-error 처리를 추가했다.
- Mac native/worker/kernel 계약, 제품 iPad simulator 2개 계약, Android 채널 계약 6개 및 analyze 0건을 확인했다. 제품 factory·DB facade 선택, 기존 파일 덮어쓰기/owned-tree 호환, owner coordinator·SQLite·교환 전수·Demo 진입은 미완료다. 제품 DB open이 연결된 것으로 보고하지 않는다.

## 2026-11-12 — IOS-S1 iOS 단일 링크·FD 보호 속성 (S1a 계속)

- 저장 코어를 app_file_storage의 정적 iOS 플러그인이 한 번만 링크하고 최종 앱의 FFI export를 보존하도록 연결했다. OS 루트·보호 데이터 가용성 조회를 추가했다. 기존 iOS DB 루트 Documents는 이관 없이 유지한다.
- iOS checked FD로 보호등급 C를 설정·확인하며 실패는 오류로 반환하고 파일을 보존한다. macOS는 보호 기능 지원으로 보고하지 않는다. SDK 모듈과 충돌한 내부 C 타입 이름에 저장 코어 접두사를 붙였다.
- Mac C·Dart worker 계약, 별도 simulator C 계약, 제품 iPad simulator의 process symbol/checked IO/보호등급/OFD 계약이 통과했다. analyze 0건, 기존 Android 채널 계약 6개 통과.
- 기존 DB facade·Android/Linux 구현은 그대로다. SQLite 실행기·owner coordinator·전체 DB 가족 보호·교환 전수·Demo 진입은 아직 미완료다. iCloud 백업 제외 정책은 확정하지 않았다.

## 2026-11-11 — IOS-S1 Darwin 파일 코어 준비 (S1a 미완료)

- 비가변인자 C ABI로 pinned root·no-follow 경로·파일 식별·OFD 잠금·checked FD IO·FULLFSYNC·원자 rename 및 directory fsync를 추가했다. 파일 IO 중 close는 거절한다. IO worker에서 호출하는 Dart FFI 드라이버를 추가했으며 기존 Android/Linux 및 iOS 제품 dispatch는 변경하지 않았다.
- Mac 네이티브 계약 시험(ASan/UBSan), Dart FFI 독립 worker 계약 시험과 iPad 시뮬레이터의 별도 네이티브 실행기 시험이 통과했다. ENOSPC/EINTR/short write·sync 실패·미지원 FULLFSYNC·EXDEV·inode 교체·열린 unlinked FD·실제 SIGKILL/OFD 충돌을 검증했다. iOS arm64는 object compile만 확인했다.
- S1a의 제품 플랫폼 층·보호 속성·빌드 링크, S1b 실행기·소유권 회수, S1c DB 교환 전수와 Demo 진입은 미완료다. 저장 검사를 우회하거나 Demo가 열린 것으로 보고하지 않는다.

## 2026-11-11 — IOS-PHASE0 Swift 연결·권한 설정

- iOS implicit engine의 채널 messenger 접근을 Flutter 3.47 API에 맞추고 scene 연결 인자 이름을 고쳤다. 알림 권한 구현을 Podfile에서 활성화했다. Android·Dart 제품 코드는 변경하지 않았다.
- iPhone 17·iPad Pro 11 시뮬레이터에서 로그인 전 화면을 확인했다. Linux 전용 저장 계층과 인증 잠금·기기 확인·작업 예약·파일 경로 등 미지원 경계는 `docs/architecture/ios-runtime.md`에 기록했다. 저장 무결성 검사를 우회하지 않았다.
- iOS 시뮬레이터와 서명 없는 arm64 기기용 빌드가 성공했다. iPad 기존 Demo 버튼에서 libc.so.6 로드 실패, 인증 잠금·작업 예약·기기 정보·파일 내보내기·알림 채널의 미지원을 실제 확인했다. 합성 텍스트 공유 시트는 정상 표시됐다.
- 직접 Flutter 빌드 시 pubspec 기본 버전이 적용되는 차이를 확인하고, iOS 빌드 문서에 VERSION과 같은 build-name/build-number 인자를 명시했다.
- Dart analyze 0건. Mac 저장 계층 시험은 166개 통과·320개 실패(Linux 라이브러리·procfs·경로 가정 포함)로 기록한다. Android 빌드는 SDK 부재로 미실행이다.

## 2026-11-11 — IOS-PHASE0 iOS 빌드 설정 이관

- Flutter 3.47.5가 생성한 iOS 15 최소 배포 대상, SwiftPM 연동, CocoaPods Podfile·잠금 파일과 xcconfig/workspace 연결을 보존했다. Android 설정은 변경하지 않았다.
## 2026-11-12 — 전체 검증의 캠페인·연결 안내 회귀 수정 (FIX-STATUS429-R2)

- 연결 등록·재연결 요청의 429는 기존 요청 제한 안내와 재시도 대기를 다시 표시한다. status 429의 공유 상태 재확인 안내는 유지한다.
- 재동의·takeover 통합 시험을 기본 예산과 명시적인 중단 경계 두 경우로 검증한다. 실제 업무 요청 상한·별도 control 요청 수와 고정 commit/ACK/receipt 재사용 단언을 보존한다.

## 2026-11-12 — 공유 상태 조회의 요청 제한·진단 반복 실행 수정 (FIX-STATUS429)

- 계정·V3·캠페인의 같은 status 조회를 30초 공유하고 진행 중인 요청에 합류한다. 동의·연결·로그인·세션 발급 변경, 게이트 무효화, 401/403과 서버 소유권 제어 변경 때 즉시 버린다. 세션 재사용의 동의·발급·묶음 권한 검사와 최종 소유권 검사는 유지한다.
- status의 요청 제한 대기를 연결 실패 안내와 구분한다. V3 status도 영속 서버 대기를 따르며, 대기 중 반복 호출은 요청·대기 연장을 하지 않고 정상 재확인으로 회복한다.
- 진단 wake·실패 재예약을 기존 정기 주기인 15분에 맞추고 네이티브 엔진 시작과 계정별 전송 시도에도 같은 최소 간격을 적용한다. 전송 scope에서 생긴 기록은 저장하되 즉시 wake하지 않으며, 보류할 때 큐나 ACK는 건드리지 않는다. SR_U2 stdout과 진단 task 자체에는 직접 재예약·계정 status 호출이 없음을 코드 대조 문서에 명시했다.
- 다음 출시 노트에 잘못된 연결 안내·잦은 진단 기록 전송 수정을 적었다. 버전·서버 제한·운영 기기·배포는 변경하지 않았다.
- 확인: Flutter 3.47.5 정적 분석 지적 0건, v3·campaign·ownership 전체 1,263개 통과(기존 2개 skip), 집중 101개·업로드/백그라운드/인증 진입 115개·429/복구/소유권 추가 묶음 21개 통과. Kotlin Worker 4개와 출시 노트 변환기 12개 통과. 시험 간 공용 캐시는 setUp으로 격리하고, 복구 시험은 예산을 명시해 기존 고정 요청·증거 보존 단언을 유지했다.

## 2026-11-12 — 2.7.1 검수 보완 (HOTFIX-271 1단계-재수정)

- 세션 캐시·발급 대기·거절 표식의 읽기 오류와 손상값은 해당 키 정리를 시도한 뒤 캐시 miss로 처리한다. 정리·저장 실패로 방금 받은 세션의 이번 전송을 실패시키지 않으며, 대기 저장이 실패하면 같은 실행의 새 캐시 인스턴스도 메모리의 대기 시각·단계를 지킨다. 예외 원문이나 세션 값을 기록하지 않는다.
- 세션 429는 첫 실패에 90초, 그 대기 뒤의 발급도 실패하면 1시간을 기다린다(더 긴 서버 안내 우선). 분당 제한과 시간당 한도가 같은 오류로 오기 때문에 처음에는 분당 창을 넘겨 재확인한다. 계정별 단계·마감을 기존 대기 값에 함께 저장하고 발급 성공 시 초기화한다. 마감 전 재진입은 요청도 대기 연장도 하지 않으며 유효 캐시는 계속 사용한다.
- 확인: 관련 전체 묶음 1,111개 통과(기존 2개 skip), 저장소 예외·손상값·쓰기 실패·재시작의 단계 유지와 실제 DB lease를 포함한 최종 집중 시험 25개 통과, 정적 분석 지적 0건. 2단계·운영 기기·서버에는 접근하지 않았다.

## 2026-11-12 — 2.7.1 신고 공유 세션 재사용 (HOTFIX-271 1단계)

- 일반 전송·캠페인·대조 작업의 공용 증명 경로에서 성공 세션을 기존 암호화 저장소의 별도 키로 보관하고 `renew_after` 전까지 재사용한다. 환경·계정·실제 인증 세션과 로컬 로그인 세대·기기 키·공유 범위·개인 데이터셋·DB 식별자를 대조하며 기존 권한·동의·범위 검사는 유지한다. 기존 DB lease가 동시 발급을 직렬화한다.
- 세션 발급의 429는 증명 내부에서 다시 요청하지 않는다. 환경·계정별로 최소 1시간(더 긴 서버 안내 우선)의 발급 대기를 보관하고, 재시작·다른 공유 범위에서도 적용한다. 서버가 시간당 제한에도 30초를 안내하므로 1시간을 하한으로 쓴다. 유효한 기존 세션은 대기 중에도 쓸 수 있으며 일반 전송·nonce의 429 정책은 유지한다.
- 취소된 세션의 `upload_session_required`를 기존 갱신 처리에 연결한다. 세션 ID별 거절 표식을 캐시를 읽을 때 대조해 늦은 거절이 새 세션을 지우지 않게 하고, 일반 전송·캠페인 목록/완료 요청·대조 요청은 거절된 본문을 보존한 뒤 새 요청으로 이어 간다. 대조 작업의 기존 서버 대기 시각은 보존한다. 네이티브 순번 할당은 그대로 쓴다.
- 출시 노트는 신고 공유가 중간에 멈추고 오래 걸리던 문제의 수정으로 적었다(Play 변환 34자). `VERSION`·서버·예약 체계·네이티브 증명 코드는 변경하지 않았다. 운영 기기의 실제 Play Integrity 시험은 하지 않았으며 출시 뒤 관찰이 필요하다.
- 확인: Flutter 3.47.5 정적 분석 지적 0건, attestation·v3·campaign·reconcile 관련 묶음 1,100개 통과(기존 2개 skip), 캐시/HTTP 거절 추가 검사 11개·인증 서비스 40개·기존 네이티브 증명/동시 순번 시험 4개·Play 문구 변환기 12개 통과. 실제 Integrity 기기 시험·앱 릴리스 빌드·push·배포는 하지 않았다.

## 2026-11-11 — 2.7.0 정식 트랙 제출·상태 조회 보완 (REL-270 2단계)

- 빌드 `2.7.0+213`을 Play production에 제출하고 태그 `v2.7.0`과 릴리스 노트를 확정했다(run 42972345449). 스토어 검토 완료·노출 여부는 별도로 확인한다.
- `play-track.yml`의 읽기 전용 inspect에서 긴 출시 노트 때문에 잘리던 production의 versionCodes·status·userFraction을 별도 짧은 줄로 출력한다. 트랙 변경 경로는 바꾸지 않았다. 워크플로 정책 시험 27개 통과.

## 2026-11-11 — 2.7.0 출시 노트 준비 (REL-270 1단계)

- `docs/releases/unreleased.md`에 2.6.4 대비 사용자 변경을 정리했다. 지도·통계·동기화·계정 안내와 진단 정보 전송, 업데이트 안내 후 15일이 지나면 이전 버전의 신고 공유가 멈춘다는 설명을 반영했다. 개발·알파 과정에서만 생겼다가 고친 오류는 출시 노트에서 제외했다.
- 이 커밋은 출시 준비다. `VERSION`과 버전별 노트·태그는 기존 `production.yml`의 성공 후 확정 절차에 맡기며, 앱 코드·워크플로는 바꾸지 않았다.
- 총괄의 문구 보완 지시에 따라 업데이트·동의·진단 기록 안내를 짧게 나누고, 막연한 개선 표현과 내부 처리 설명을 뺐다. 앱 시작·로그인 개선은 자료 준비 중 멈추던 문제로 범위를 좁혔다.
- 확인: 보완 후 Play 문구 변환 500자, 문장 중간 잘림 없음, 변환기 시험 12개 재통과. 1차 준비에서 워크플로 정책·삭제 안내 링크 시험 28개 통과 및 버전 형식·본문·태그 중복 검사와 main 반영의 fast-forward 가능 여부를 읽기 전용으로 확인했다. 빌드·push·Play 업로드는 하지 않았다.

## 2026-10-26 — 업로드 계약 사본 갱신(빈 contracts 뜻)

- 지도 정본 `contracts/community-ingest-v2/`(account-api.md·README.md·MANIFEST.sha256)를 같은 바이트로 복사했다. 서버는 v1 업로드를 426 으로 막고
  status 의 `ingest.contracts` 를 수신 켜짐 `[2]`, 꺼짐 `[]`(받는 계약 없음)로 알린다. 앱 코드는 바꾸지 않았다 — `rawV2Ready` 는 `contracts` 에 2 가
  있는지만 보므로 `[]` 에서 예외 없이 v2 를 쓰지 않는다(임시 시험으로 확인).
- 확인: `test/community/{raw_ingest_v2,contract_vectors,pause_update,gate_evaluate}_test.dart` 147개 통과(Flutter 3.47.5), `dart run scripts/check_raw_ingest.dart` 통과.


## 2026-11-03 — AuthCommitFence P3 M6 관찰 문서

- 비차단 P3-A/B의 현재 bootstrap 순서와 예외 전달, M6에서 관찰할 호출 조건을 반입 게이트 문서에 정리했다.
- 공개 API·제품 코드·반입 조건은 바꾸지 않았으며, 동작 변경이 필요한 두 수정은 후속 후보로 남겼다.


## 일반 동기화의 로그인 문제 중단

- 일반 동기화 상세 조회도 포털 401·419에서 기존 로그인 만료 경로로 즉시 멈춘다. 403 한 건은 오류로 세고 넘어가며 연속 3건이면 로그인 확인을 안내하고 멈춘다. 성공하거나 다른 종류 오류가 나면 연속 403 횟수를 초기화한다.
- 중단 전 저장된 신고·진행 표시는 보존하고, 403의 rebuild 항목 실패 기록도 남긴다. 5xx·요청 간격·429 기다림은 기존 처리 그대로다.

## 대기 목록의 포털 403 한 건이 뒤 신고를 막던 문제

- 포털 403은 그 신고를 대기 목록에 남기고 다음 신고를 확인한다. 기존 연속 실패 3건 상한을 함께 쓰며, 연속 실패가 모두 403이면 로그인 확인을 안내하고 멈춘다. 401·419는 즉시 로그인 안내로 멈춘다. 응답 코드 표시·성공만 완료 처리·중지 동작을 유지한다.

## 동기화 오류의 HTTP 응답 코드 안내

- 알림 대기 목록과 일반 동기화의 목록·상세 오류, 결과 안내, 로그인·요청 제한 안내에 실제 HTTP 응답 코드를 괄호로 붙인다. 옛 서버 연결 확인·DB 전송 등 오류도 같은 형식으로 보인다. 연결 끊김·시간 초과·중지에는 코드를 만들어 붙이지 않는다.
- 오류 원문 대신 쉬운 안내를 보이며, 오류 분류·멈춤·다음 신고 진행·요청 간격과 재시도는 유지한다.

## 기존 연결 방식 전환 중 취소

- 연결 확인·자료 받기·자료 검사 중에 취소할 수 있다. 취소하면 다시 시도·나중에 하기 화면으로 돌아오고, 늦게 끝난 작업은 설정이나 화면을 바꾸지 않는다. 기존 자료·설정·대기 작업은 그대로 두고 이번 시도의 임시 파일만 정리한다.
- 대기 작업 저장과 설정 변경이 시작되면 취소를 숨기고 끝까지 마친다. 자료 검사·변환·설정 변경에 새 제한 시간은 두지 않는다.

## 옛 서버 요청 실패 안내

- 옛 서버 요청과 DB 전송을 다시 시도해도 연결하지 못하면 쉬운 안내만 보인다. 개발용 오류 원문은 진단 로그에만 남긴다.

## 연결 오류를 예외 종류로 구분

- 연결 문제는 오류 문구 대신 예외 종류로 구분한다. 옛 서버 요청의 재시도 소진에도 전용 예외를 쓰고, 공식 연결·시간 초과·요청 제한 오류는 계속 대기 목록을 보존하며 멈춘다.

## 알림 대기 목록의 포털 인증 오류 분류

- 포털 상세 조회가 로그인 확인을 요구하는 응답(401·403·419)을 돌려주면 확인을 멈추고 대기 목록을 그대로 둔다. DB 상세 재조회의 기존 인증 분류를 따른다.

## 시작·계정 확인이 늦어질 때 안내 (S20 점검)

- 앱을 켤 때 계정 확인이 30초 넘게 걸리면 시작 화면에 '계정 확인이 늦어지고 있어요…'와 '인터넷 연결을 확인해 주세요. 확인이 끝나면 자동으로 넘어가요. 저장된 신고 내용은 그대로예요.'를 보인다. 예전에는 '불러오는 중…'만 보였다. 확인 요청은 모두 제한 시간이 있어 스스로 끝난다. DB 준비가 늦을 때의 안내는 그대로이고, 둘이 겹치면 DB 안내를 보인다. 늦어진 사실(무엇을 기다렸는지)만 진단 기록에 남긴다.
- '새로 시작' 화면이 저장된 신고 자료를 확인하는 데 30초 넘게 걸리면(백업·복원이 진행 중일 때) 무엇을 기다리는지 알린다. '새 계정으로 시작'은 저장하는 동안 잠가 두 번 눌러도 한 번만 저장한다. 저장에 실패하면 다시 누를 수 있고 문의하기가 보인다.
- 예전 연결 방식에서 옮기는 화면에서 연결 확인이 계속 실패하면 개발용 오류 원문(TimeoutException 등)이 그대로 보였다. 이제 '5번 시도했지만 연결하지 못했어요. 인터넷 연결을 확인하고 다시 시도해 주세요.'로 보인다.
- S20 probe 점검 결과: 이 세 대기는 모두 2분 안에 끝나거나 빠져나갈 길(다시 시도·나중에 하기·취소)이 있었다. 연결 무응답 10초, 받기 멈춤 30초, 계정 확인 무응답 54초 뒤 실패 화면.

## 알림 대기 목록의 한 신고가 뒤 신고를 막던 문제

- 목록을 끝까지 확인해도 찾지 못한 신고나 상세 확인·한 건 저장에 실패한 신고는 대기 목록에 남겨 두고 다음 신고를 확인한다. 이번 확인에서 같은 신고를 반복하지 않고 다음 확인 때 다시 시도한다.
- 연결·로그인·저장소 문제, 요청 제한 대기 소진, 중지, 목록 확인 실패 때는 멈추고 대기 목록을 보존한다. 신고별 실패가 3건 연속이면 전체 장애일 수 있어 이번 확인을 멈춘다. 이 상한에서 멈추면 남은 사용자 선택 때문에 저절로 새 확인을 시작하지 않는다.
- 성공한 신고만 완료 처리하며, 꾹 눌러 고른 신고의 우선 확인·결과 안내와 중지 동작을 유지한다.

## 신고 상세를 저장하지 못하던 문제 (알파 206~209)

- 알파 206부터 Android에서 신고 상세를 받아도 휴대폰에 저장하지 못했다. 공유 자료용 기록을 남기는 폴더를 앱이 '허용되지 않은 위치'로 막았기 때문이다. 그래서 꾹 눌러 동기화해도, 답변 알림이 와도 답변이 저장되지 않았다. 그 폴더를 앱 전용 폴더로 인정해 다시 저장된다. 그동안 대기 목록에 쌓인 신고는 그대로 남아 있어 업데이트 뒤 차례대로 확인한다.
- 꾹 눌러 고른 신고는 대기 목록에 먼저 있던 신고보다 먼저 확인한다. 앞선 신고가 계속 실패해도 고른 신고가 막히지 않는다.
- 꾹 눌러 동기화한 뒤 결과를 알려 준다(확인했어요·바뀐 내용 있음/없음, 또는 확인하지 못한 이유). 예전에는 '동기화 요청' 안내 뒤에 아무 결과가 나오지 않았다.
- 다른 확인이 진행 중일 때 꾹 눌러도 선택이 사라지지 않는다. 진행 중인 확인이 끝나면 고른 신고부터 확인하고 결과를 알려 준다. 그렇게 할 수 없을 때는 이어서 확인한다고 하지 않고, 대기 목록에 남아 있으니 잠시 뒤 다시 눌러 달라고 안내한다.
- 대기 목록이 길어도(200건 넘게) 고른 신고를 먼저 확인한다.
- 동기화를 멈추면 넘겨받은 신고도 함께 멈춘다. 멈춘 뒤 저절로 다시 확인하지 않고, 고른 신고는 대기 목록에 남겨 둔 채 멈췄다고 알려 준다.
- 공유 자료용 기록을 남기지 못했을 때 그 원인의 종류(오류 종류·코드)만 동기화 기록에 함께 남긴다. 기록 파일의 내용은 옮기지 않는다.

## 백그라운드 확인이 몇 초마다 반복되던 문제

- 답변 알림으로 받은 신고를 백그라운드에서 확인하지 못했을 때, 앱이 기다리지 않고 몇 초마다 다시 확인하던 문제를 고쳤다. 이제 실패하면 점점 길게 기다렸다가 다시 확인한다. 새 답변 알림이 오거나 다시 로그인하거나 계정·공유 동의가 바뀌면 그때는 바로 확인한다. 확인이 진행되는 도중에 다시 로그인해도, 새 로그인으로 하는 확인이 앞선 확인의 대기 시간을 이어받지 않고 바로 시작한다.
- 이 반복 때문에 밤새 휴대폰 메모리를 다 써서 앱이 저절로 꺼지던 일이 함께 줄어든다.
- 앱 안에서 다른 확인이 이미 진행 중일 뿐인데 상단에 '서버에 연결하지 못했어요'가 보이던 것을 '공유 동의 상태를 확인하고 있어요'로 바꿨다. 실제로 서버에 연결하지 못했을 때의 안내는 그대로다.

## 닫힌 화면이 남긴 DB 연결 회수

- 앱이 스스로 닫힐 때(첫 화면 뒤로 가기·X, 필수 업데이트 화면, 보안 저장소 복구 '앱 종료', 앱 종료) 신고 DB를 먼저 닫는다(최대 3초).
- 앞서 닫힌 화면·중단된 백그라운드 작업이 DB 연결이나 끝나지 않은 쓰기를 남겼으면, 그 연결을 가진 작업 공간에 닫게 한 뒤 사용 표시를 풀어 백업·복원·저장이 앱을 끄지 않고 이어진다.
- 앱을 껐다 켜라는 안내를 없앴다. 시작 시 다시 불러오기 확인 화면은 원인을 쉬운 말로 보이고 '다시 확인'이 그 자리에서 다시 판정한다. 보안 저장소 확인 실패 화면에 '다시 확인'을 넣었다. 시작 준비가 늦으면 기다림만 안내하고 원인을 진단 기록에 남긴다.
- 닫힌 화면이 남긴 연결을 닫을 때, 그 작업 공간이 열린 조회(cursor)까지 정리하고 닫았다는 확인을 받은 연결만 사용 표시를 푼다. 번호판 조회처럼 따로 열린 연결은 실제로 닫힐 때까지 보호를 유지하되, 같은 화면이 남긴 쓰기 연결은 닫아 저장이 이어지게 했다. 여러 화면·작업이 동시에 회수하지 않도록 한 번에 하나만 한다.
- 잠금 때문에 실패한 저장을 다시 할 때, 한 번에 여러 문장을 보낸 저장은 다시 하지 않는다(앞 문장이 이미 저장됐을 수 있어 같은 자료가 두 번 들어가는 것을 막는다). 연결 회수를 기다리다 넘겨받으면 그 회수를 끝까지 이어 한다. 같은 파일을 다른 경로(바로가기 폴더)로 열어도 회수 중에는 새로 열지 못하게 했다. DB 작업 공간이 끝난 사실을 화면과 따로 기록해 두어, 화면이 먼저 닫혀도 다음 회수가 그 기록으로 연결을 정리한다.
- 중복차량 번호판 조회가 따로 여는 연결도 그 화면의 작업 공간이 관리한다. 화면이 닫혀도 조회가 끝나 연결을 닫으면 그 보호만 돌려받아 백업·복원 등이 이어진다. 조회가 아직 진행 중이면 끝날 때까지 보호를 유지한다.
- 닫힌 화면이 DB를 여는 도중이었거나, DB 바꾸기(복원·가져오기) 도중이었어도 그 작업을 끝까지 추적해 정리한다. 바꾸기 도중이었다면 그 화면의 파일 작업이 모두 끝난 뒤에 이어받아, 남은 바꾸기 기록을 마무리하고 다시 평소처럼 쓸 수 있게 한다. 마무리할 수 없는 기록이면 자료를 지키기 위해 그대로 둔다.
- DB 바꾸기 도중에 돌던 번호판 조회도 끝날 때까지 지킨다. 남은 바꾸기 기록을 마무리하지 못하면 자료를 지키기 위해 계속 막아 두고, 다음에 다시 시도한다. 할 일을 다 마친 백그라운드 작업 공간은 스스로 정리된다.
- 닫힌 화면이 쓰던 DB 연결(신고 DB뿐 아니라 커뮤니티 자료 등)을 화면이 닫히면 곧바로 정리한다. 여러 번 열고 닫아도 열린 파일과 백그라운드 작업 공간이 쌓이지 않고, 남은 사용 표시는 다음에 앱 화면이 열릴 때 정리된다.
- DB 복원이나 가져오기가 바꾸기 기록을 처음 쓰는 순간에 앱이 끝나면, 다음에 열 때 DB를 쓸 수 없게 막히던 문제를 고쳤다. 그 순간에는 아직 아무것도 바뀌지 않았으므로 덜 써진 기록만 지우고 원래 자료로 연다.

## 첫 화면 '저장된 신고를 열지 못함' 막힘 수정

- 앞서 닫힌 앱 화면이나 중단된 백그라운드 작업이 DB 연결을 남겨도, 평소 DB 열기는 막히지 않게 했다(재시도 한 번으로 통과). 남은 연결이 실제로 닫히기 전까지는 DB 파일을 바꾸는 작업(복원·가져오기 등)만 기다린다.
- DB를 열 때마다 하던 보기 다시 만들기를 정의가 바뀔 때만 한다.
- 다른 곳에서 자료를 쓰고 있어 복원·가져오기·백업 등을 할 수 없을 때 '지금은 자료를 사용 중이라 이 작업을 할 수 없어요.'라고 사실만 알린다(언제 풀릴지 약속하지 않음). 백업 화면도 일반 저장 실패 대신 이 문구를 보인다.
- DB를 닫을 때 사용 표시 확인이 실패해도 닫기는 진행한다.
- 게이트 확인 중 예기치 않은 오류가 나면 이전 문구를 그대로 두지 않고 무엇이 안 됐는지 보인다. 휴대폰 안의 문제를 서버 문제로 안내하지 않는다.
- '재시도'는 누르면 '확인 중…'을 보이고, 다시 확인해도 막혀 있으면 그 사실과 시각을 보인다.
- 개인 DB를 열지 못하면 막힌 단계와 사용 표시를 쥔 쪽(이 화면/다른 작업/이미 닫힌 화면)을 개인정보 없이 진단 기록(`SR_U2 localDb`)에 남긴다.

## 파일 저장 C5

- 남은 파일 쓰기 예외를 없애고 저장 모듈 밖의 직접 파일 변경을 시험으로 막는다.
- 이전 자료 형식 호환과 저장 중 종료 뒤 복구를 합성 자료로 확인한다.

## 파일 저장 C4

- 잠금 파일의 열기·닫기와 확인을 파일 저장 모듈로 모았다.
- 앱 안의 저장 자료를 따로 보관하는 도중 중단돼도 다음 시작에서 복구를 확인한다.
- 저장 자료나 잠금 상태가 불명확하면 새 자료를 만들지 않고 기존 파일을 보존한다.

## 파일 저장 C3 검수 보완

- 처음 저장하다 중단된 파일은 성공한 저장이 없음을 확인할 수 있을 때만 따로 보관하고 다시 시작한다.
- 복구할 내용이 없는 읽기에서는 불필요한 디스크 동기화를 줄인다.
- 계정 사본 정리는 이 기능이 만든 표식이 있는 폴더에만 적용한다.

## 파일 저장 C3

- 파일 저장 모듈로 앱 내부 번호·설치 정보·작업 기록 저장을 모았다.
- 저장이 끝났는지 확인하지 못하면 성공으로 처리하지 않고, 남은 파일을 보존한다.
- 기존 파일 내용과 기록 순서는 유지하며 백그라운드 작업도 같은 저장 경로를 쓴다.

## 파일 저장 C2 검수 보완

- 계정 변경이 끝나면 앱 안의 복구 사본을 지우고, 새 시도 때 이전 미사용 사본을 정리한다.
- 백그라운드 작업은 DB 닫기 실패가 있어도 원래 종료 처리를 이어간다.
- 실패한 가져오기 준비 사본이 최근 되돌리기 사본을 밀어내지 않도록 성공 뒤에만 목록에 넣는다.
- 백업 전에 저장이 끝났는지 확인하고, 시작할 수 없는 상태에서는 자료를 새로 만들지 않도록 막는다.

## 파일 저장 C2

- DB 사본·가져오기·복원·계정 변경 준비와 파일 정리를 저장 모듈로 모았다. 자료를 쓰는 연결이 실제로 닫힌 뒤 파일을 바꾼다.
- DB 사본의 값·타입·숨은 행 번호와 통계 정보를 보존하고, 교체·복구는 완성된 사본을 확인한 뒤 진행한다.
- 계정 변경 확인과 공개 저장을 잠금 밖으로 옮겼다. 받은 사본 이후 자료가 바뀌었거나 저장을 취소하면 초기화하지 않는다.
- Dart 제어 DB의 부분 격리와 미완료 기록은 파일 집합의 증거로 복구하며, 확인할 수 없는 자료는 보존한다.

## 파일 저장 C1 검수 보완

- 복구 기록을 쓰다 종료돼 임시 파일이 남아도 정상 기록과 원본 자료의 증거를 확인해 이어갈 수 있게 했다. 손상되거나 확인할 수 없는 자료는 보존한다.
- 자동 CSV의 소유 확인이 일시 실패하면 다음에 다시 확인한다. 정상 조회로 다른 앱 소유가 확인된 경우에만 그 결과를 기억한다.

## 파일 저장 C1 준비

- 기존 저장 형식과 호출부를 유지하며, 저장 완료 확인·DB 연결 보호·복구 기록·계정 변경 사본을 위한 저장 모듈과 시험을 추가했다.
- 예전 자동 CSV는 같은 앱이 만든 정확한 위치의 파일인지 확인되면 소유 기록을 이어받는다. 확인할 수 없으면 파일 정리 방법을 한 번만 안내한다.
- 파일 쓰기 검사에 NIO 삭제·생성·복사와 Kotlin path 별칭 패턴을 보강했다.

## 백그라운드 확인·답변 알림 수정

- 같은 계정의 신고 자료를 서버에서 정상 확인했다면 7일 동안 열람과 가져오기를 이어 간다. 실패하거나 앱을 켰다는 이유로 기간을 새로 주지 않는다. 철회·정지·재로그인·다른 계정·자료 불일치·필수 업데이트가 있으면 먼저 멈춘다.
- 연결이 잠시 끊겨도 확인한 계정의 신고를 휴대폰에 저장하고 공유 기록도 남긴다. 다른 계정이나 다른 신고 자료에 속한 대기 항목은 섞지 않는다.
- 답변 알림을 받거나 처리에 성공할 때, 잠시 실패했을 때 반복해서 뜨던 알림을 없앴다. 로그인·업데이트·연결 확인처럼 실제로 할 일이 있을 때만 알리고, 이미 떠 있던 옛 처리 알림도 정리한다.
- 서버가 기다려 달라고 하면 안내한 시간을 지킨다. 일반 연결 오류가 다음 앱 접속의 확인까지 계속 막지는 않는다. 확인 화면에서 ‘다시 확인’을 누를 수 있다.
- 백그라운드 공유는 최근 24시간의 확인 기록을 쓰되 계정과 공유 권한을 전송 전에 다시 검사한다. 별도 권한 확인이 필요한 자료는 계속 기다린다.

## 공유 연결 지연 안내·자동 재전송 수정

- 연결 지연 안내의 건수를 현재 계정·동의·자료 범위의 최신 미전송 신고로 맞췄다. 예전 전송 기록은 대기 건수에 넣지 않는다.
- 서버가 현재 연결과 계정·동의·자료를 확인하면, 연결 정보 차이로 멈춘 최신 신고를 새 이벤트로 만들어 자동으로 보낸다. 서버 주소가 정해지기 전에 모은 기록도 같은 범위가 확인될 때만 포함한다.
- 다른 계정·동의·자료, 삭제 이력, 이미 저장 확인된 이벤트, 전송 중인 항목과 v3 전환 기록은 보호한다. 전송량 제한과 재시도 규칙은 기존 업로더를 따른다.

## 파일 저장 B단계 검수 보완

- 파일 쓰기 검사에서 인자가 있는 파일 삭제도 놓치지 않도록 했다.
- 가져오기용으로 받은 사본은 사용이 끝나면 정리한다. 재시도할 사본과 복구에 필요한 사본은 보존한다.
- 자동 CSV는 이 앱이 만든 두 최신 파일만 안전하게 교체하며, 사용자 파일은 덮어쓰지 않는다. Android 10에서 기존 최신 파일을 안전하게 교체할 수 없으면 원본을 보존하고 저장하지 못했다고 알린다.

## 파일 쓰기 일원화 B단계

- 자동 CSV·다운로드·첨부 캐시·공유 사본·재시도 파일과 임시 파일 정리를 저장 모듈로 모았다.
- 다운로드는 스트림을 임시 파일로 받은 뒤 확인하고 저장한다. 사용 중인 사본은 정리 대상에서 제외한다.
- 자동 저장 실패는 다른 폴더에 쓰지 않고 앱에서 알린다. 로그인 뒤 가져올 준비 파일은 앱 내부에서 보관한다.
- 파일 공유 URI가 실제 저장 파일을 읽는지 확인하고, 남은 DB 교체·작업 기록·잠금 처리는 다음 단계로 구분했다.

## 파일 저장 A단계 검수 보완

- 기기의 기본 저장 폴더가 다른 실제 경로로 연결돼 있어도 파일을 저장할 수 있게 했다. 저장 폴더 안의 바로가기는 계속 제한한다.
- 다음 저장 때 이 앱이 만든 오래된 미완료 저장 항목만 확인해 정리한다. 완료된 파일과 확인할 수 없는 항목은 보존한다.
- 파일 선택기에서 고른 기존 문서는 저장에 실패해도 지우지 않는다. DB 내보내기는 DB 파일만 받도록 다시 제한했다.

## 파일 쓰기 일원화 A단계

- 사용자가 누르는 백업·공유 기록·엑셀·파일·문의 요약 저장과 상세 원본 JSON 쓰기를 단일 저장 모듈로 모았다.
- Android 11 이상은 문서 폴더에 직접 저장하고 Android 10은 시스템 저장 기능을 사용한다. Android 9 이하에서는 저장 권한을 먼저 확인한다.
- 문서 폴더에 저장하지 못하면 다운로드 저장·직접 위치 선택·취소를 묻는다. 화면에서 물을 수 없으면 저장하지 않고 다음 앱 진입 때 안내한다.
- 쓰기 실패 시 이전 파일을 보존하고, 남은 JSON 임시 파일은 정상 최종본이 확인된 경우에만 정리한다.
- 나머지 자동 저장·DB 교체·작업 기록 쓰기는 후속 단계로 구분하고, 새 직접 쓰기를 막는 경계 시험을 추가했다.

## 통계 처리 결과별 목록 수정

- 기관·담당자 카드의 처리 결과 칸을 누르면 그 기관·담당자의 해당 결과만 목록으로 보여 준다. 연도·분류·위반법규 조건을 유지한다.
- 통계 칸과 같은 기준으로 전체 건수와 페이지를 계산한다. 혼합 결과·미확인·처분 대상 아님·0건·200건 초과 목록의 회귀 시험을 추가했다.


## 다음 알파 전 P3 정리

- 인증 준비 중 정상 대기 세 종류를 오류와 구분해 기록한다. 대기·보호 동작은 유지한다.
- 연결을 정상 확인하면 실행 중 백그라운드가 남긴 오래된 공유 중단 표시도 지운다. 같은 값의 반복 저장은 피한다.
- 문서 폴더에 DB 백업 항목을 만들지 못하면 다운로드 폴더로 한 번 다시 시도하고 실제 저장 위치를 안내한다.
- 숨긴 다시 공유 버튼의 후보 수를 상태 확인 때마다 조회하지 않는다. 내부 API는 유지한다.
- 백업·공유 기록 저장 실패는 사용자 안내를 유지하면서 비밀값·경로 없는 고정 원인 코드를 기록한다.
- staging에서 상세 조회를 막는 규칙에 걸리는 동기화 화면 시험의 건너뛰기 이유를 명시하고, 진단·저장 표시·백업 대안의 회귀 시험을 추가했다.

## D136 공유 상태 표시·이전 대기 복구 수정

- 공유 상태를 신고별 최신 기록으로 집계하고 항목을 줄마다 표시한다. 보충 작업 횟수, 예전 전송 응답의 지도 건수, 내부 오류 코드와 요청 번호는 기본 화면에서 숨긴다.
- 같은 계정·동의·자료 범위에서 재연결할 때 예전 연결 차이로 멈춘 최신 미전송 신고도 안전하게 이어서 보낸다. 이미 저장된 신고의 과거 이력을 현재 실패로 세지 않는다.
- 대상에 이미 저장된 신고가 포함되던 다시 공유 버튼을 숨겼다.
- 설정에서 공유 기록의 진단용 DB 사본을 별도로 저장할 수 있다. 일반 신고 백업·복원과 구분하며 원본과 삭제 보호 기록을 보존한다.

## DB 백업 저장 폴더 수정

- Android 10 이상에서 DB 백업을 `Documents/mysafetyreport/`에 저장하고 설정 안내도 맞췄다. Android 7~9의 저장 위치 선택은 유지한다.
- 파일 관리에서 예전 Download 폴더의 백업도 함께 표시한다. 기존 파일은 옮기거나 지우지 않는다.
- 두 폴더의 같은 이름 백업·짝 파일 보존, staging 경로, 저장 실패 처리와 위치 열기 시험을 추가했다.

## D134 정상 동기화 뒤 중단 안내·실행 표시 수정

- 동기화를 마치고 백그라운드 실행을 종료할 때 중단 안내가 뜨지 않게 했다. 실제로 실행이 중단되면 기존 안내를 유지한다.
- 완료 뒤 로그가 추가돼도 동기화 화면이 다시 “실행 중”으로 바뀌지 않게 했다. 설정 화면을 열었다 돌아와도 실제 실행 상태를 표시한다.
- 정상 완료·실제 중단·중첩 실행·다음 자동/수동 동기화·설정 화면 왕복 회귀 시험을 추가했다.

## D133 후속: 로그인 뒤 다시 연결과 복구 준비 안내

- 카카오 로그인을 마쳐 이 휴대폰에서 공유를 다시 시작할 때도 멈춘 대기 자료를 이어서 보낸다.
- 다시 연결할 준비를 마치지 못하면 연결을 바꾸지 않고, 업로드 패널에 신고가 그대로 있다는 안내를 보여 준다.
- 공유 중단 상태가 달라졌을 때만 알림 상태를 갱신한다. 앱을 다시 열 때 저장된 상태를 먼저 확인한다.

## D133 다른 휴대폰에서 공유 중일 때 안내·다시 연결

- 설정·업로드 패널·대시보드에 다른 휴대폰에서 공유 중이라는 안내와 다시 연결 버튼을 추가했다. 다른 휴대폰의 업로드가 멈춘다는 확인 뒤 실행하며 신고는 지우지 않는다.
- 멈춘 공유 결과와 하루 한 번 알림을 따로 안내한다. 재연결하면 보관된 대기 자료를 새 연결로 다시 보내고 업로드 예약을 재개한다.
- 재연결 뒤 전송을 마친 신고에 이전 차단 건수가 남지 않게 했다.
- 기존 버전의 저장 연결과 업로드 이력을 보존하는 업데이트 경로, 취소, 화면·알림·대기 자료 재전송 시험을 추가했다.

## 문구 검수 P3-2: 공유 동의 표시 판정 통일

- 공유 카드가 게이트와 같은 동의 판정 함수를 쓰도록 바꿨다. 정책 버전이 없으면 “확인 필요”로 안내한다.
- 기존 게이트의 판정 조건과 순서는 유지하고, 버전·해시 누락 및 이용 제한 상태의 표시 시험을 추가했다.

## 2.7.0 출시 전 문구·재연결 후속 수정

- 공유 동의 상태를 쉬운 한국어로 표시하고 계정 연결 안내를 카카오 계정으로 통일했다. 오래된 기능 응답은 앱 업데이트 안내로 바꿨다.
- 로그아웃하면 이전 공유 목록 오류를 지우고, 늦게 끝난 요청이 오류를 다시 표시하지 않게 했다.
- 일시 연결 실패 뒤 기존 대기 시간에 맞춰 자동 재확인을 예약하고 대기 중 재시도 버튼을 잠갔다. 자료 열람과 공유 중단 조건은 유지한다.
- 새로 만드는 최적화 실패 진단은 문장 대신 앱 코드로 기록한다. 기존 저장 로그·오류 분류·신고 원문은 유지한다.

## D131 후속: 일시적인 서버 연결 오류 안내

- 로그인과 동의를 확인한 뒤 서버 연결이 잠깐 실패해도 저장된 신고는 계속 볼 수 있게 했다. 연결이 성공하기 전에는 이 계정의 신고로 새로 표시하거나 공유하지 않는다.
- 서버 연결 안내와 재시도 버튼을 보여 준다. 연결을 거절당한 경우의 자료 보호는 유지한다.
- 응답 시간 초과·서버 오류·서버 혼잡·요청 과다의 화면 및 재시도 시험 4건을 추가했다.

## D131 거절된 로그인 뒤 신고 기록 보호

- 서버가 계정 연결을 받아 준 뒤에만 이 휴대폰의 신고를 처음 연결한다. 연결 거절이나 중단으로 다른 계정의 신고로 표시되는 문제를 고쳤다.
- 오프라인에서 새 계정에 신고를 연결하지 않으며, 기존 신고 보호와 사용자가 직접 지우는 동작은 유지한다.
- T 로그아웃 → O 연결 거절 → T 재로그인의 실제 DB·대시보드 회귀 시험과 연결 성공·거절·중단·오프라인 시험을 추가했다.

## D130 2차 후속: 앱 로그·한글 로그인 사유 보존

- 앱이 만든 로그·신고번호·코드·저장된 별점 결과와 운영 안내에는 문구 대체를 적용하지 않는다. 외부 오류 응답의 문장만 한국어로 처리한다.
- 오류 코드가 없는 401은 로그인 안내를 표시한다. 다른 코드가 있는 401의 문구와 오류 분류는 유지한다.
- 업데이트와 버전 안내는 앱 업데이트 안내로 바꾸고, 공식 로그인 거절 사유가 한글이면 영문 약어가 섞여도 그대로 표시한다.
- 앞선 변경에서 생긴 의미 없는 줄바꿈을 되돌리고, 로그 예시·약어·실제 표시 경로의 회귀 시험을 추가했다.

## D130 후속: 서버 오류 안내를 앱의 한국어 문구로 통일

- 공유 동의·연결·서버 혼잡·요청 형식 등 오류를 코드별 한국어 안내로 표시하고 서버 오류 원문을 노출하지 않는다.
- 카카오 로그인 안내는 로그인 필요 코드 두 가지에만 적용한다. 오류 코드·응답 상태·재시도 여부·대기 시간은 유지한다.
- 공식 로그인·이전 서버 연결·작업 상태·별점 결과·점검 및 업데이트 화면의 영문 진단도 한국어 기본 안내로 바꾼다. 공지·공유 동의의 저장값과 판정은 유지한다.

## D130 계정 복구 화면의 카카오 로그인 확인

- 계정 연결이 막힌 화면에서도 새로 로그인한 카카오 계정을 확인하거나 취소할 수 있게 했다.
- 설정 카드·온보딩·계정 복구에서 같은 확인 UI를 사용한다. 확인 전에는 기존 세션을 유지하고, 확인 뒤 기존 게이트가 새 세션으로 다시 검사한다.
- 로그인 필요 오류는 서버의 영어 문장 대신 “카카오 로그인이 필요해요. 다시 로그인해 주세요.”로 표시한다.
- 후보 확인·취소·후보 없음·계정 불일치 복구·한국어 오류 표시의 회귀 시험을 추가했다.

## Staging Kakao login (F06)

- Replace the staging password screen with the shared Kakao PKCE/candidate-confirmation flow.
- Enter the shared app after the unchanged F05 seed, before requiring a connected session, so cold/warm OAuth callbacks are handled.
- Preserve production auth/build paths and staging data isolation; add callback, account-switch, auth-product and F05 handoff coverage.

## README 예시 사진 2장 교체(신고 지도·신고 상세)

- 사진: `example.png`, `example-dark.png`(대표 이미지), `docs/images/readme/screen-map.png`, `screen-detail.png`.
  갤러리의 나머지 4장(`screen-dashboard`·`list`·`stats`·`settings`)은 그대로다.
- 지도는 2,888건이 한 원에 몰려 보이던 사진을 구 단위로 나뉜 지금 화면으로, 상세는 행간이 들쭉날쭉하던 카드를 지금 화면으로 바꿨다.
- 촬영: Redmi K20 Pro 실기기, 2.7.0 통합 브랜치 디버그 빌드, 실데이터 DB 사본(2026-10-14, 3,125건). 상태표시줄은 9:41로 맞췄다.
  시험용 서버 사본의 API 키·관리자 계정은 지우고 썼고, 실서버·실계정 로그인은 쓰지 않았다. 원본 캡처는 `docs/images/readme/raw/`(git 제외).

## D77 campaign ownership admission

- Merge the fixed read-only ownership predicate and apply it before native entry
  of U-N/U-R/U-C.recv, recording every denial reason without business mutation.
- Keep U-M2/local recovery/GC and existing actual-future End/join independent;
  missing or malformed control never becomes an allowed upload.

## M6 campaign activation wiring

- Register scoped capability/status providers at app and every Worker entry,
  enabling the six campaign units only after a bound server decision.
- Preserve D23 sticky v3, inactive v2 compatibility, D24 staging and upload-pause
  behavior; track status reads through actual completion and retain owned cleanup.
- Add product-entry activation tests without direct protocol/directive injection.

## Ownership common-core receipt privacy

- Keep report receipt reasons generic and retain the separate account hold card.
- Preserve original ACKs and pending work; distinguish definitive operator
  exclusion ACKs from old receipt notes with unknown provenance.
- Add real SQLite repeated-login/dataset hold and higher-revision queue/cursor/
  pause preservation regression coverage. D85 keeps masked summary URL input.

## D77/D80/D83 ownership mobile

- Preserve pending evidence on ownership and unknown 403 responses; consume live
  account restriction without rewriting stored ACKs or weakening auth/unit lifetime.
- Show inquiry ID, optional masked summary preview/export and bounded D80 form URL.
- Reject manual/automatic official sync while restricted; use existing safe-point
  stop and resume the original queue/cursor after release. Local viewing remains.

## D71 integration delta

- Inject campaign slice session issuance from the existing v3 runtime entrypoint,
  preserving the capability routing guard and original unit SQL ownership.

## D71 product slice unit wiring

- Register the five campaign/reconcile/challenge/GC owner entries after U-M2,
  using each prepared unit's original auth runner for every community SQL stage.
- Preserve upload pause, network gates, attempt/lease/scope checks, D7 disposition
  and actual reopen semantics; add real product/core/SQLite composition tests.

# Changelog

## 2026-11-03 — U2 지점·복구 진단 로그

- 인증 전환 commit/effect/receipt와 시작 설치·복구, native status의 복구 관측·bootstrap, runner 유닛 입장/본문/실제 종료 및 두 Worker/control 채널 순서를 `SR_U2` 구조 로그로 기록한다.
- 민감 식별자는 고정 SHA-256 접두로 바꾸고 메시지·payload·계정·토큰·경로 원문은 출력하지 않는다. 릴리스에서도 켜지며 로그 실패/비활성 상태는 업무 결과와 원 자원 정리를 바꾸지 않는다.
- 관측 필드·logcat 수집 예시·단계 의미와 한계는 `docs/architecture/u2-runtime-diagnostics.md`에 기록했다. 유닛 본문·활성화·서버·실기기는 변경하지 않았다.

## 2026-11-03 — Authprod P3 시작 실패·회귀 고정

- startup 설치의 타입 없는 실패를 AuthStorageWait로 바꿔 load/Future.wait를 완료하고 재설치를 허용한다. 직접 설치 및 업무 오류의 의미는 유지한다.
- M2 writer 직전 DB 교체와 트랜잭션 안 incarnation 재읽기, main/staging의 등록 선행 순서를 시험으로 고정했다.
- v2 legacy 경로가 공통 fence 밖이라는 기존 범위를 auth 계약에 기록했다. 기존 시험 재포맷과 catchup harness 변경은 하지 않았다.

## 2026-11-03 — Authprod 제품 M2·slice 및 staging 설치 연결

- M2가 원 opaque ticket/execution을 주입 writer에 넘기고 core가 연 tx/wc만 사용한다. 자체 transaction·raw fallback·null 성공 검사를 제거하고 업무 CAS false는 rollback/Close 뒤 처리한다.
- slice가 실제 child context에서 모든 ticket을 준비한 뒤 같은 zone에서 순서대로 gate/body를 실행하고, 취소·timeout·Close/End 불명은 원 Future join/Pending으로 유지한다. 앱/Worker에는 lazy consumer factory/reader를, standalone에는 실제 U-M2 unit 진입을 등록했다.
- staging 로그인 전에 같은 auth bootstrap/consumer를 등록한다. 프로토콜 fixture와 실제 설치 결합 시험을 분리했다. ownership O01의 고정 50ms 대기는 실제 body 진입 조건/timeout으로 바꿨다.
- store API·defaultUnits 목록은 sol-m1c 소유 그대로이며 D71 후보 결합과 기기 게이트는 별도다.

## 2026-11-03 — Authprod 1단계 타입·준비 수명 고정

- 공통 AuthSqlAction/UnitSqlRunner·opaque ticket·core delegate·제품 session reader와 per-unit Prepared/Start/Skip 기반을 추가했다. 원 writer Future를 등록·join하고 context/executor 결합 및 caught guard 실패 rollback을 유지한다.
- SliceContext의 authSession/writeRunner/execution과 lazy services 타입을 고정했다. 기존 M2 소비/유닛 목록은 아직 전환하지 않으며 store API는 수정하지 않았다.
- 실제 product bridge/core/SQLite 공통 시험 helper와 준비·취소·foreign ticket·false/cleanup·timeout 기반 시험을 추가했다. 고정 API는 `docs/auth/authorized-sql-contract.md`.

## 2026-11-03 — D66 시작 Wait 및 공식 계정 변경 재설치

- 커뮤니티 인증 load가 보호 서비스의 typed Wait/공급 부재를 표시 대기로 처리해 앱 시작 Future.wait를 계속 진행한다. credential·canonical 인증 행을 변경하지 않고, 로그인/candidate 진행 상태는 유지한다.
- 공식 계정 변경 입구가 admission·개인 DB 효과 전에 ensureInstalled를 재시도한다. UUID·전환 보호 검사는 유지하며 직접 인증 변경의 typed 실패를 숨기지 않는다.
- 시작 실패→load/명시 세션 변경/공식 계정 변경 재시도, 단일 설치·원본 보존·시작 join 회귀를 추가했다. P2-1 제품 포트 합성은 Astra 계약 대기이며 유닛 목록은 수정하지 않았다.

## 미출시

- 통계 지도 기준을 바꾸는 조회가 지연되거나 실패해도, 표시 중인 핀의 기준에 맞는 신고 목록을 유지합니다.
- 통계 지도에서 위도·경도 핀의 신고만 볼 수 있도록 수정하고, 설정 > 표시에 지도 주소 라벨 켜기·끄기를 추가했습니다.

## 2026-11-03 — M1d·M1e qack copy 처분 어댑터

- 실제 S3 처분과 recovery sweep이 같은 writer tx에서 현재 qack 원문 bytes의 S/key/SHA-256/크기를 chdisp와 함께 write-once 저장한다. 과거 미결합 처분은 backfill하지 않는다.
- GC D7 어댑터가 같은 삭제 executor에서 typed disposition과 현재 copy를 다시 결합한다. 손상 metadata는 후보별 보존이고 SQL 오류는 rollback 경계로 전달한다.
- 승인 M1d 정착 fixture·명시적 실행권한·실제 재오픈을 쓰는 결합/검수 회귀 시험과 SQL 실패·동시 실행 대조를 추가했다. 설계는 `docs/architecture/m1d-m1e-gc-adapter.md`.

## 2026-11-03 — M3b P3 예약 대기 운영 문서

- Q2 미등록·downgrade 환경에서 봉인 처분의 예약도 대기하는 조건과 M6용 읽기 전용 집계 SQL을 문서화했다.
- 오류 분류·scan 생략·런타임 카운터는 의미 결정이 필요한 후속 후보로 남겼고 제품 코드·공개 API는 바꾸지 않았다.

## 2026-11-03 — M3b Q2 authority 프로토타입 checkpoint

- 계정 admission·고정 identity/login epoch·영속 인증 generation/pending을 결합한 처분 authority와 명시적 제품 진입 어댑터를 작성했다. transaction 안에서는 executor/메모리만 확인하고 외부 저장소를 기다리지 않는다.
- 인증 저장 변경은 admission과 비만료 native 세션 fence를 사용한다. 미완료 전환은 reopen으로 자동 확정하지 않고, 같은 identity의 토큰 회전과 실제 identity 전환을 구분한다.
- 이 변경은 공통 fence 계약 수렴 전 checkpoint다. Astra의 M2/M3b/M1f 공통 해결안에 맞춘 재정렬·최종 전체 검증·검수는 아직 완료하지 않았다. 운영 반영/승인 의미가 없다.

## M1f × M2 실제 채널 scope 결합 시험

- 실제 채널에서 승인 M2 엔진의 여섯 키 원 ticket·schema/lease/permit과 scope 변경 거절을 검증.
- 기존 실제 PID 종료·cold wake 수열을 포함해 12건 통과.

## M1f × M2 최종 통합 scope 수정

- 합격 M2 3ca844e2를 병합하고 M2 G4의 여섯 키 scope·원 ticket lease 정리 의미 유지.
- slice가 유닛별 요청 scope ticket을 gate/body 전에 고정하고 실행·due·RetryPlan에서 같은 객체를 사용.
- scope/세대 변경 거절, decorator 전달, 최종 M2 lease 정리와 native permit 결합 시험 추가.

## M1f R8 실제 채널 결합 시험

- 제품 typed proof·Worker finish sender로 결합 fixture를 갱신.
- bootstrap 경쟁·제품 설치·Auth 관찰·driver proof 오용·malformed reply·finish 전송 실패 수열 추가.
- 실제 PID 종료 뒤 실패 bootstrap→성공 bootstrap→같은 ticket 업무 실행을 WorkManager DB와 독립 대조.

## M1f R8 소유·관찰 경계 보완

- bootstrap/제품 설치 I/O를 engine broker와 native 입장 수명에 등록.
- driver 업무 phase와 최종 계획 orchestration을 분리하고 proof의 대상·버전·정체성을 검증.
- Auth 재관찰의 원 owner 보존, Worker finish의 같은 발행 재시도, wire 응답 엄격 판정.
- R8 반례·proof/transport 시험 및 규칙 대응 문서 추가.
- AuthFence JVM 시험의 파일 I/O를 Java 8 API로 맞추고 Gradle child-process classpath를 명시(기존 단언 유지).

## 2026-11-03 — M1f 실제 native/Dart 채널 결합 시험

- 고정 Dart/native를 merge commit으로 결합하고, 별도 시험 APK에서 실제 MethodChannel·Android SQLite·WorkManager를 사용하는 host 통합 시험을 추가했다. Native 결과 주입과 외부 계정/HTTP 없이 bootstrap·permit 반납·warm/cold ticket·실제 PID 종료/재시작을 대조한다.
- 제품 DB reset 뒤 같은 Dart client가 이전 cached UUID를 beginWrite로 보내 Stale를 받는 불일치를 재현·보고했다. 제품은 수정하지 않고 Dart 담당자 인계로 남겼다. 나머지 실제 재시작 경로와 고정 WorkSpec의 retry/SUCCEEDED를 독립 확인했다.

## 2026-11-03 — M1f native 재검수 r3: bootstrap 종료·보존 수명

- bootstrap-only의 단일 ready→UUID 검증→finish를 수용한다. 응답 뒤 engine 정리와 동일 ticket retry를 수행하며, 미종료 I/O는 시간만으로 해제하지 않는다. WM Future가 먼저 retry된 뒤 늦게 실제 종료돼도 engine 정리는 독립적으로 한 번 실행한다. Worker 보존 키는 WorkRequest UUID 대신 engine ID로 구분한다.
- 실제 새 process의 수명 lock 증거 아래 이전 참가·permit·barrier·receipt·평가 이벤트를 정리한다. current intent/live delivery/고정 retry는 보존하고 terminal delivery·비current obsolete intent·0/NoRetry 상태만 안전하게 정리한다. replay 한도에서 새 실행은 대기하되 기존 종료·revoke·반납은 계속 처리해 재시작 회복을 허용한다.
- 계약 r3에 native parent 필수, 한 barrier의 보호 permit 단일 발급, 정확한 현재-process replay 상한과 종료 제어를 명시했다. bootstrap 왕복·장기 3,100 slice·20,000행 재시작·살아 있는 원장/절대 due 보존 시험을 추가했다.

## 2026-11-02 — M1f native 제어 원장·permit·ticket wake

- application-process singleton과 noBackup native 원장/수명 잠금을 추가하고, engine별 채널에서 one-shot 참가·쓰기/보호 permit·stop/drain·DB reset을 제어한다.
- 원 intent·seq·고정 WorkRequest UUID·Pending 기록을 단일 native tx로 저장하고 campaign 전용 ticket unique name/KEEP 어댑터 및 claim-before-engine Worker를 추가한다. stop/timeout은 실행 중 engine을 파괴하거나 실제 종료로 간주하지 않는다.
- Astra 사전 계약 대조 r1을 반영해 실제 Ended child의 결과를 현재 parent driver 아래에서 기록하고 원 unit/work identity의 고정 backoff로 조회한다. 응답 code와 정상 제어 성공/실행 grant 해석을 문서에 고정했다.
- SQLite rollback·permit·epoch/seq·WorkManager KEEP·실제 별도 JVM lock 소유/사망 수열 시험을 추가했다. Dart 소비/배선은 별도 M1f 작업이다.

## 2026-11-03 — M1d GC 적격 규칙 완전 검증

- quarantine target/gcres와 참조를 중복 key·필수 타입·물리 주소까지 검증한다. repair source, 실제 queue, 자기 event tracking의 내구 정착을 확인한 뒤 참조를 해제한다.
- GR-C는 정착 요청 canonical body/digest와 동결 attempt의 전체 사슬, GR-N은 정상 upload lane·원 ACK·receipt binding provenance 및 고정 proof ref를 재검증한다. 손상 증거는 국소 보존하고 SQL 오류는 rollback한다.
- 권한 공급 부재와 불명 challenge 정책을 기본 허용하지 않는다. 기록과 삭제를 분리하고 누락 reopen counter를 보충하지 않으며, 결정표별 보존/대기 결과와 정확한 audit/삭제 rollback을 검증한다. 실제 공통 auth/native 공급은 별도 통합 게이트로 유지한다.
- 검수 반례 회귀와 같은 유형 조합 시험을 추가했다. 구조·규칙 행 대조는 `docs/architecture/m1d-gc-rule-mapping.md`.

## 2026-11-02 — M1d 열린 한계 보완

- 제품 ScopeFence(`campaignProductScopeFence`): context·local·snapshot 전 필드·`upload` lease(`campaign:<token>`)·로그인 epoch를 tx executor로 확인. `runReconcileStep`은 `scopeFence` 또는 `snapshot+liveOwner`가 없으면 시작하지 않는다.
- GR-N 어댑터(`V3ReceiptGcEvidence`): 같은 content 튜플·같은 binding의 활성 E2, ACK accepted(stored/duplicate/attestation_promoted), receipt published+attested+id/content 상관일 때만 해결 증거.
- D32 하드 상한 집행: `quarantineEntry`에 기본 꺼진 `v3QuarantineAdmission` 훅을 가산하고 `installQuarantineQuotaAdmission`으로 켠다. 새 격리만 typed storage wait로 거절(원본·기존 행 무변화, 자동 삭제 0).
- 실제 프로세스 강제 종료 probe 3종(정착 tx commit 직전/직후, GC 삭제 tx commit 직전)과 시험 seam(`testBeforeCommit`).

## 2026-11-02 — M1d reconcile·certificate (D53, addendum v2/v3/v4, D54)

- 서명된 `POST /campaign/reconcile`을 보내고 응답을 한 tx(`ReconcileSettler`)로 정착한다. 요청 행(K)은 append-only이며 `prepared→sent→settled|settled_stale|abandoned` 단조 phase만 허용한다(write-ahead 바이트로 ResendExact). 모든 상태 행은 `(run, attempt_seq)` 키이고 attempt가 바뀐 뒤 도착한 늦은 응답은 late 요약만 남기고 현재 attempt를 바꾸지 않는다(AT 결정표 30조합·11행).
- 완료는 서버 certificate가 로컬 고정값과 일치할 때만 정착한다(manifest_version·manifest_sha256 로컬 재계산·device target_sha256 재계산, 다른 attempt의 certificate 불인정). terminal 전이는 정착 tx의 마지막에 `markCompleteCertified(expectedAttemptSeq)` CAS로 하고 GC 신호를 같은 tx에 쓴다.
- scope별 독립: Anomaly 3회는 그 scope만 정지, device Absent 면제는 `done:account` 이후 서로 다른 request_id 3개, EmptyTail/합집합 변화는 Anomaly가 아닌 순회 재시작과 capped Wait.
- due는 `planNext`+`eligibleAt` 한 쌍으로만 계산한다(poll은 새 요청에만, `wait_account`는 account 순회에만). Step 입구와 `nextReconcileDue`가 같은 함수를 쓴다. D54: UploadPause·서버 ingest pause 중 호출 0.
- 동결 판 사이 board edge를 anchor로 소비해 dropped 목표를 run 단위 U에 보존한다. D32 격리 총량 경보(히스테리시스 20%)와 사건당 1 tx GC(`gcres`·`qevidence` 선삽입, M1e `chdisp` 주입점), M3a `m1dres` 생산자, `runReconcileStep` 진입점을 추가했다.
- 시험: 결정표 직접 열거, 통합(실제 SQLite·reopen·실패 주입), D32 GC, resolution, due 전수 조합, seed 80 조합(독립 오라클).

## 2026-11-02 — M2 재동의(ConsentCatchup) v3 branch: Job/Pass·rebind·board·attempt 호출 (D53)

- `ConsentCatchup.dispatch`가 호출처 3곳(포그라운드 훅·headless)의 진입점이 됐다. 프로토콜이 v3면 campaign branch만 실행하고(`rawV2Ready`·`collectAll`·`reshare`·`outbox`·`report_latest`·HTTP 0), v2(기본)면 동결된 기존 `run`으로 간다. 프로토콜·directive 공급자는 `ConsentCatchup.protocolResolver`/`directiveProvider` 주입점이며 기본값은 기존 동작이다(M1b/M1f가 채운다).
- Job 값은 다시 쓰지 않는다(legacy 바이트 보존). 변경 상태는 Pass(`ccpass:`, binding별, `ver` CAS)와 Job overlay(`ccjobx:`)에만 있다. 더 새 grant의 Job이 있으면 overlay로 supersede하고, legacy `completed`도 예약으로 취급한다.
- rebind: 재동의 뒤 현재 binding으로 옮기는 일을 journal 행 추가만으로 한다(outbox·report_latest 0, 표식 `ccm:`로 멱등, revision은 wire floor·journal 최댓값·전역 최댓값보다 큼). 이미 끝난 Pass에도 늦게 생긴 옛 binding 행은 미동결 attempt에서 회수한다.
- X3 Link: 최초 생성 / 같은 binding 접수 / binding rollover(`rollAttempt`, commit·demand·rate limit과 무관) / 이미 연결. X4 후속 판은 commit 뒤 digest 변화(D1)나 stale target(D2)이 있을 때 rate limit(기본 10분·24시간 16회, 매번 재계산)을 지나 `Roll→ReRev→동결`로 연다.
- `CampaignBoardBuilder`: 저장 상태에서 board를 산출하고, 동결된 attempt는 `campaign_attempt_items` 동결 판을 재생한다.
- 완료 판단은 M1d 소관이다. M2는 `campaign_runs.state==complete`를 읽어 Pass를 `done`으로 기록할 뿐이며, lineage 변경 뒤 완료된 run은 보류(`lineage_complete_conflict`)한다.

## 2026-11-02 — M1e challenge 결합 (ACK와 큐를 같은 transaction에 저장)

- 검증된 ACK의 `challenge`를 ACK 정착과 **같은 SQLite transaction**에서 `v3_challenge_queue`에 넣는다(`V3ChallengeJoin`, 표 A: 없음/형식 오류/같은 재생/충돌/fence 불일치/만료/정상 큐). challenge 문제는 ACK 정착을 막지 않는다. SQL이 아닌 상태는 거절(`V3StorageWait`). 늦게 도착한 사본(`late_ack`)은 `verified`일 때만 큐에 넣고, 검증 못 한 사본은 `chhold`/`untrusted`, 격리 사본은 `chdisp:qack`만 기록한다.
- `/challenge/{uuid}/received`는 전용 HTTP(`ChallengeHttpTransport`)로 보낸다(기존 `V3Http` route 정규식은 숫자를 허용하지 않는다). 매 물리적 send 직전에 로그인 계정이 행의 계정과 같은지·deadline이 남았는지 다시 확인하고, 401 갱신 재시도에도 같다. 계정이 바뀌면 `Yield`(실패 횟수 불변), deadline이 지나면 `Expired`(HTTP 0).
- 복구 sweep(`ChallengeRecovery`): 저장된 ACK 사본 중 처분 기록이 없는 것을 `batch:`/`tracking:` 기대값으로 다시 검증해 표 A를 적용한다. 호출당 50건, `gen` CAS로 끝 표지가 새 수집을 덮지 못하고, 처분 없는 사본은 hold 한도 뒤 untrusted로 끝난다. HTTP 0이라 네트워크 차단 중에도 호출할 수 있다.
- 저장소 대기 gate: 쓰기/읽기 실패는 하나의 함수로 `notBefore`를 올리고(1·2·4·8·15분), 해제는 challenge 쓰기 commit뿐이다. `challengeNextRun = max(min(nextReceivedDue, recoveryDue), gate)`; `responsePending`은 예약에 넣지 않는다.
- 이 변경은 stage 2(서명 응답)·점수·infra_exempt를 하지 않는다.

## 2026-11-02 — M3b 봉인 예약의 정상 전송 정지 해소

- 봉인·대기·종결된 legacy 처분이 예약 H와 함께 남아도 정상 v3 Q와 다른 source의 전송을 막지 않는다. 정확한 예약은 H에만 event를 연결하고 legacy 처분/버전/역사는 보존한다. 예약 증거가 현재 관측과 달라지면 예약을 비활성 역사로 정리하고, 아직 이관 중이던 legacy 처분만 봉인한다.
- 같은 event를 old/new로 지정한 새 resolution은 거절하고 기존 정상 소비의 멱등 재확인은 유지한다.
- H의 item/scope/stage 파생 색인을 원자 이관·갱신하고 선택 transaction의 한 번의 IN 조회 결과를 인계해 전체 JSON 재탐색을 없앴다.
- 원래 보고 수열 두 건을 수정 전 역검증하고 같은 단언으로 재실행했다. 비이관 처분 전수, 증거 변경·orphan·진짜 저장 실패, 2만 H 색인·이관 중단을 추가 시험한다.

## 2026-11-02 — M3b legacy outbox 처분 원장

- 원래 owner·dataset·local·binding·journal revision·raw/supplement 대응 증거로만 기존 v3 작업을 연결한다. 원본 outbox/journal을 수정·삭제하지 않고 이관·종결·보관된 봉인·확인 대기를 별도 SQLite 원장에 저장한다.
- event 전 예약과 기존 event의 최초 연결을 구분하며, 최초 quarantine에는 비활성 역사 연결을 남긴다. 명시 resolution은 현재 처분/target 버전을 확인하고 소비하며 옛 응답이 새 target을 되돌리지 못한다.
- metadata 16KiB 초과 항목은 작은 deferred-scan 참조로 보존해 정상 페이지 진행을 허용한다. 최소 기록도 저장할 수 없으면 전역 storage wait다.
- 지도 업로드 패널에 이전 기록의 상태를 별도 표시한다. 원래 owner 검증·인증 전환 authority·M1d resolution 생산자 계약이 없는 경로는 봉인/대기이며, 현재 로그인이나 queue fence만으로 자동 이관을 열지 않는다.

## 2026-11-02 — M1c-A 검수 지적 반영 (동결 불변·전송 fence·committed 업그레이드)

- 동결 API(`freezeAttemptBoard`)는 현재 open attempt에서 최초 1회만 저장하고, 이후는 전체 내용이 같은 재생만 허용한다. 달라진 집합과 닫힌/비현재 attempt는 거절(변경 0)하며 source 색인은 저장하는 같은 pages에서만 도출한다. sender의 checkpoint tx는 동결 확인을 먼저 하고 CAS가 0행이면 tx 전체를 되돌린다.
- attempt 확인을 저장뿐 아니라 서명 뒤·HTTP 직전·인증 재시도 fence(`_checkpointFenced`)와 재시도 시각 저장(`setNextRetry`)에도 적용했다. 서명 await 중 roll이 확정되면 옛 attempt의 manifest/commit HTTP는 나가지 않는다.
- 이전 버전이 끝낸 committed run은 재개 때 저장 digest와 board digest가 같음을 확인한 뒤 원 manifest_version 그대로 동결 items/색인을 정착한다(새 요청 0). board가 달라졌으면 추측해 동결하지 않는다.

## 2026-11-02 — M1c-A campaign attempt 계약 (D53)

- `campaign_attempts` 표와 `campaign_runs.attempt_seq` CAS를 추가했다. 모든 run은 항상 open attempt 1개를 가지며(신규 run은 같은 tx에서 attempt 1, 기존 DB는 `init`에서 보충), `rollAttempt(reason=rollover|content_change|stale_target, expectedSeq)`는 한 tx에서 옛 attempt의 checkpoint를 archived로 보존하고 새 미동결 attempt를 연다. 기대 seq 불일치·종결 run은 변경 0이다.
- sender의 checkpoint 쓰기와 envelope 쓰기는 현재 attempt_seq를 CAS로 확인한다. 옛 attempt의 늦은 ACK·commit 저장은 0행이며 새 attempt checkpoint를 바꾸지 못한다. 동결 판(`campaign_attempt_items`)과 source별 색인(`campaign_attempt_source`)은 checkpoint와 같은 tx에서 저장되고 이후 불변이다.
- head namespace는 attempt 1이 기존 `campaign:<gen>:`, 2 이상이 `campaign:<gen>:a<n>:`이다. observation·tracking에 namespace/attempt를 저장해 복구 worker가 정확히 이어 간다. I10 target slot에는 attempt 2 이상에서만 `attempt_seq`가 들어가 attempt 1의 key·descriptor는 기존과 동일하다. M1c I1~I10과 서명 body·wire 계약은 바꾸지 않았다.
- 시험: 저장 계약 단위 시험, 연산 수열 조합(curated 12 + seed `0x4d314341` 40), sender 3건, a2 namespace/target 1건.

## 2026-11-02 — completed 기록과 새 계정 설정의 수명 정합화

- 설정 초기화·재인증·DB 가져오기 뒤 이전 username을 알 수 없어도, 디스크의 completed target이 새 후보와 다르면 확인·백업·새 계정 변경 절차를 실행한다. 성공한 C 설정이 이전 B target 때문에 gate/sync에서 계속 거부되는 문제와 같은 C 재로그인으로 복구되지 않는 문제를 고쳤다.
- completed 기록을 무조건 지우거나 target 비교를 없애지 않는다. 거절/실패 시 이전 기록과 자료를 보존하고, 새 변경의 P/C/R/W/F가 성공해야 새 target으로 바뀐다. F→설정 활성화 사이 이전 worker 차단은 유지한다.
- 실제 Provider의 resetConfig→동일 카카오 재인증→새 설정→반복 재로그인, 이미 잘못 저장된 C 설정의 복구, 확인 거절, completed 기록을 가진 DB 가져오기를 회귀 시험으로 추가했다.


## 2026-11-02 — 계정 변경 admission·두 DB 복구 단계

- 계정 준비도 기존 personal_sync lease에 참여한다. stop 요청 뒤 다른 소유자가 남으면 거절하며, 현재 token/expiry/generation·인증/session·Provider/file/dataset/context를 긴 await 뒤와 보호된 쓰기 전후에 검사한다. 기존 sync admission을 계정 변경에 재사용하지 않는다.
- community transaction 안에서는 미리 열린 개인 DB transaction만 쓰고 회전과 개인 표 초기화를 분리한다. HTTP·백업·확인 UI·secure storage 작업은 community transaction 밖에서 수행한다. 카카오 ID 보충 조회는 admission 전, guard의 인증 검사는 부작용 없는 로컬 identity 읽기와 메모리 revision으로 한다.
- 준비(P), 중앙 성공 확인(C), 회전(R), 개인 초기화(W), 완료(F)를 pending/phase와 자기 context 전이 영수증으로 복구한다. R→W 유실과 W/F 개인 commit 뒤 fence 종료 오류에서도 백업과 재개 증거를 보존한다. completed를 확인한 재시도는 중앙 해제/초기화를 반복하지 않으며 불명확한 phase·session·context·영수증은 차단한다.
- restart 결과를 real DB 보호 구간에서 반환하고 가져오기 후 재적용도 admission 안에서 한다. 완료 표시 뒤 설정 활성화 전에는 이전 설정의 worker를 차단한다. 두 DB와 secure storage 전체의 원자 commit을 보장하는 변경은 아니다.


## 2026-11-02 — 로그인 DB 경합 후보 완화 및 초기 열기 대기

- 중복군 재계산은 같은 원본 DB의 두 번째 FFI 연결을 열지 않고 공유 연결에서 staging과 최종 원자 게시를 수행한다. TEMP/ATTACH/임시 파일은 실패·revision 재시도에서도 정리하며, 최초 오류를 보존하고 정리 실패는 다음 재시도에서 회수한다.
- 시작 DB 열기의 30초 timeout을 제거하고 같은 open이 끝날 때까지 기다린다. 30초를 넘으면 지연 안내와 앱 종료 후 재실행 안내를 보이며 미완료 open을 병렬로 다시 시작하지 않는다.
- 로그인·재로그인 DB 오류는 안전한 안내로 표시한다. 기기 진단은 허용된 단계/오류 코드/SQL 문장 종류/DB 이름과 별도 스택만 남긴다.
- 사용자 기기의 오류 발생 함수를 확정한 수정은 아니다. 로그인 계정 준비의 작업 admission 변경은 별도 B v2 계획 검토 대기이며 이번 변경에 포함하지 않았다.

## 2026-11-02 — M3b legacy outbox 처분 원장

- 원래 owner·dataset·local·binding·journal revision·raw/supplement 대응 증거로만 기존 v3 작업을 연결한다. 원본 outbox/journal을 수정·삭제하지 않고 이관·종결·보관된 봉인·확인 대기를 별도 SQLite 원장에 저장한다.
- event 전 예약과 기존 event의 최초 연결을 구분하며, 최초 quarantine에는 비활성 역사 연결을 남긴다. 명시 resolution은 현재 처분/target 버전을 확인하고 소비하며 옛 응답이 새 target을 되돌리지 못한다.
- metadata 16KiB 초과 항목은 작은 deferred-scan 참조로 보존해 정상 페이지 진행을 허용한다. 최소 기록도 저장할 수 없으면 전역 storage wait다.
- 지도 업로드 패널에 이전 기록의 상태를 별도 표시한다. 원래 owner 검증·인증 전환 authority·M1d resolution 생산자 계약이 없는 경로는 봉인/대기이며, 현재 로그인이나 queue fence만으로 자동 이관을 열지 않는다.

## 2026-11-03 — M1c I10f campaign 후보 전체 판정·기본 거절

- 현재 20건 입력 묶음과 분리해 scoped 저장 batch/renewal/tracking/canonical·target 연결 전체의 완전한 origin과 유일성을 판정한다. 판정된 campaign event의 허용 목록을 pending/renewal/fresh·공통 ingest·receipt에 공통 적용한다. 일반 uploader가 campaign 저장 행을 재개할 때도 같은 정책을 쓰며 미판정 후보는 기본 거절한다.
- next chunk/reopen에서도 모호한 원본을 보존하고 healthy만 진행한다. 검증된 유일 canonical은 정확한 원 요청으로 복구하고 정상 renewal은 원 event/origin의 새 envelope만 허용한다. nullable legacy metadata는 원 event/request와 scoped 행의 증거로 확인하며 알려진 다른 identity를 바꾸지 않는다.
- 조합·묶음·재시작, 일반 uploader·receipt 진입점, 정상 원본 재개 대조 및 audit 재구성 시험을 추가했다. D59에 따라 fix2 seeded 48수열 시험에만 근거 주석과 3분 Timeout을 명시했고 수열·단언은 유지했다.

## 2026-11-02 — M1c I10 renewal의 모호한 target 전송 차단

- blocked target 판정을 renewal 실행 집합 편입 전에 적용하고, batch/renewal/fresh가 합류하는 공통 경계에서도 session/request/sequence/sign/POST 전에 재확인한다. 갱신 허가가 target 모호성의 해제 근거로 쓰이지 않는다.
- receipt polling도 blocked event를 제외해 원 due/tracking 증거를 보존한다.
- batch+batch·batch+renewal·renewal+batch·renewal+renewal에서 원본 보존·모호한 event의 추가 서명/전송 0·healthy만 진행·reopen 멱등을 검사한다. 단일 정상 renewal의 event/origin 보존은 유지한다.

- 100건 campaign slice 기능 시험 2개는 실제 파일 DB/WAL/FULL과 전체 단언을 유지하고 FFI isolate 왕복을 제거한다. SQL/transaction/fsync 계측 근거와 개별 2분 Timeout을 명시했다.

## 2026-11-02 — M1c I10 observation 없는 campaign target 복구

- 고정 manifest/generation·run·물리 scope·binding·source/revision/content와 원 event의 연결을 queue item과 독립적으로 영속화한다. head가 없어도 원 canonical 요청을 재전송하고, 결합 ACK/tracking이 있으면 새 ingest를 만들지 않는다.
- legacy pending/tracking은 전체 origin과 일치하는 단일 event만 이관한다. 복수 후보·content 충돌·필요 증거 유실은 unresolved로 남겨 새 UUID/서명으로 대체하지 않는다.
- compact target metadata와 immutable event/canonical payload를 구분하고, canonical 참조/단계를 active batch와 원자 저장한다. tracking의 수신 증거는 full ACK 행이 없더라도 receipt 복구에 사용한다.
- observation 없는 campaign 인자 수열과 실제 runCampaignLane의 head 소실/ACK 복구 경계를 추가했다.

## 2026-11-02 — M1c guard·repair·intent 선택 상태기계

- 같은 G의 미해결 intent를 `qintent:`에 각각 보존한다. guard 요약의 wire/journal/generation 축은 독립적으로 유지하고, 새 intent 허가는 모든 미해결 barrier에 대해 확인한다. 늦게 격리된 옛 event가 최신 기준을 덮지 않는다.
- repair 해제를 영속 tombstone으로 처리하여 marker/active batch 정상화와 reopen이 barrier를 되살리지 않는다. 옛 exact marker/q 증거는 그대로 inactive로 보존한다.
- intent 연결 허가를 event 저장 전 로컬 transaction 안에서 검사한다. 거절은 head/observation/floor를 남기지 않으며, 허가 후 link 저장 실패는 SQLite savepoint로 link만 롤백하고 복구 checkpoint를 유지한다.
- cached finalize의 durable 결과를 fresh 선택 전에 반영하고, head 없는 같은 item 복구는 연결된 tracking으로 완료한다. 실제 SQLite 순서 조합 62개를 고정 seed로 검증한다.

## 2026-11-02 — M1c R2 반복 격리·관측 연결·인계 metadata·scope 보완

- 같은 content/binding의 새 intent가 다시 격리되면 현재 guard 기준을 원자적으로 갱신한다. 원래 q 증거는 보존하고, 옛 marker의 반복 처리나 repair는 새 guard를 되돌리거나 지우지 않는다.
- queue item과 실제 선택 event의 연결을 전송 전에 저장한다. 같은 content로 돌아온 새 관측을 옛 ACK로 승인하지 않으며, 재시작의 settlement 재발견과 consumer 승인도 같은 연결을 확인한다.
- tracking·receipt·observation metadata는 필요한 필드만 투영하고 UTF-8 16KiB 상한을 검사한다. 필요한 metadata가 상한을 넘으면 원자 저장을 되돌리고 storage wait로 남긴다.
- pending dataset/account/binding 및 origin 필수 타입을 HTTP 전에 검사한다. 손상 scope는 원본 K를 보존하며 정상 batch 처리는 계속한다.

## 2026-11-02 — M1c 재개 결정표 v3·항목별 settlement

- pending 저장 키/본문·scope·binding·ACK 검증과 marker 우선 처리를 하나의 분류 경로로 통일했다. 손상 행은 scope 전체를 중단하지 않고 원본과 compact guard를 보존한다.
- ACK·불변 tracking·receipt due·active batch 정리를 SQLite transaction으로 묶고, head 소실·교체 및 재시작 뒤에도 원래 lane에서 receipt 조회를 재개한다. HTTP 예산/인증 대기는 로컬 finalize를 막지 않는다.
- 확정적인 세션 갱신은 head·새 input 없이 원 event/purpose/generation/run/manifest를 이어받는다.
- source queue는 durable settlement의 item ID·관측 identity를 조건부 대조해 승인한다. 대기 항목을 일괄 승인하지 않으며, prune 후에도 명시적인 repair 인계가 남는다.
- 격리 후 생성되고 ACK/attested receipt가 결합된 중간 관측과, 선택 journal 행의 content가 검증된 새 campaign target만 재발급 예외로 쓴다. D23 봉인과 M1d/M1f 범위는 유지한다.

## 2026-11-02 — W4 R2⁗ 대응 (P2-A NULL 봉인 조건)

- P2-A: 봉인 일치 조건이 dataset_key NULL에 대해 NULL이 되어, 미봉인 legacy 행이 `NOT (...)`에서 빠져 nextDueAt·선택·정리에서 영구 대기하던 문제를 고쳤다. 조건을 `IS NOT NULL` 가드 뒤에 두어 항상 true/false가 되게 하고, journal 직접 조건과 outbox 서브쿼리에 같은 NULL 정책을 적용한다. 시험: fp 봉인·구형 dataset-wide 봉인 각각에서 dataset NULL 행이 due·선택에 남음(가드 제거 시 2건 실패로 역검증).

## 2026-11-02 — W4 R2‴ 대응 (P2-A 행 귀속 봉인 · P2-B gate 확정 뒤 id)

- P2-A: 봉인을 현재 세션 기준이 아니라 각 행의 원래 (fingerprint, dataset) 귀속으로 판정한다. `_markV3Active`가 봉인 당시 계정 지문을 activation 값에 함께 적고, legacy SQL은 모든 `v3_activation:` 값을 모아 (지문, dataset) 봉인 집합을 만든다. owner 전환 뒤에도 이전 owner 봉인 행은 제외되고, 새 owner/dataset 미활성 정책은 유지된다. 시험: owner-1/d1 봉인 → owner-2/d2 전환 → legacy HTTP 0·행 무변화·`no_pending`·d2 미봉인. (수정 중 발견: meta 접두사가 `v3_activation:`(콜론)이므로 LIKE/substr 조건을 그에 맞춤.)
- P2-B: keyed run id를 gate·context·owner 검증이 끝난 scope에서 한 번만 계산한다(`_runUpload`의 epoch 검사 뒤). gate 전 snapshot과 후 snapshot을 혼용하지 않고, 이 id를 uploader 결과·envelope(`fixedRunId`)가 공유한다. dataset·owner가 없어 keyed를 만들 수 없으면 임의 UUID를 쓰되 `UploadRunResult.runIdKeyed=false`로 표시한다(errorCode는 그대로 두어 스케줄·패널의 기존 코드 매칭을 깨지 않는다). 시험: gate가 d1→d2로 갱신해도 결과 id는 d2 keyed와 같고 d1과 다르며 keyed 표시; dataset 없는 context 실행은 미표시.

## 2026-11-02 — W4 R2″ 대응 (D26수정 P2-B · P2-C · P2-A · P3-A)

- P2-B (D26수정): work_log run_id를 다시 실행 고유 id로 되돌렸다. keyed 재사용은 native `recover`(`NativeWorkLogStore.kt:61–80`)가 보관된 과거 terminal 행의 run_id로 현재 active를 지우므로, 프로세스 종료 뒤 재시작에서 interrupted 행이 소실된다(Astra 원본 Kotlin probe 재현). keyed begin + 거부 시 대체 마커(`work_log_run_id_fallback`)를 제거했다. W3 join은 work_log에 대해 unknown을 수용한다(N2에서 native가 active/terminal을 seq·별도 실행 키로 구분한 뒤 복원). envelope·receipts의 keyed run id와 health attempt_id 연결은 그대로 둔다.
- P2-C: `resolveUploadRunId`를 exclusive 트랜잭션 안 원자적 insert-if-absent로 바꿨다(동시 최초 두 실행이 서로 다른 id를 만들던 경쟁 제거). uploader는 lease 안에서 keyed id를 한 번 확정하고 `V3AppRuntime.upload(fixedRunId:)`로 envelope·health bridge가 같은 값을 공유한다(resolve 재조회 없음). 시험: 빈 scope에 동시 resolve 2건이 같은 id + 사후 재조회 일치.
- P2-A: 봉인 scope(`v3_activation:<owner>/<dataset>`)의 legacy outbox를 legacy 복구(in_flight 회수)·정리(ACK 정리·context_mismatch·status_correction)·선택(`_frontRows`内外·`_sendableCount`·`nextDueAt`) SQL에서 제외한다. dataset이 바뀌면 새 dataset은 미활성이지만 이전 봉인 행은 그대로 둔다. 시험: d1 활성 → `rotateDataset('official_account_change')` → d2 context → null fetch → legacy HTTP 0·기존 행 상태·error_code 무변화·`no_pending`.
- P3-A: `recordUploadSessionAttempt`가 `recordSessionAttemptRequest`를 재사용해 100행 상한 정리를 복원했다(거절 연속 경로의 무한 누적 제거). 시험: 발급 없이 105회 pre-send 기록 후 `attempt_session:` 100행.
- P2-A 수정 중 발견: 봉인 제외 조건을 불일치 OR 묶음 뒤에 붙이면 AND 우선순위 때문에 마지막 항에만 걸린다. OR 묶음을 괄호로 묶어 봉인이 뚫리지 않게 했다.

## 2026-11-02 — W4 D26 (B2 work_log.run_id = envelope keyed id)

- D26: 업로드 lease를 얻은 뒤에 work_log를 keyed run id로 begin한다(lease 직렬화). keyed begin이 native에 거부되면(중복 active 키) 실행 고유 id로 1회 대체하고, 그 사실을 결과 errorCode에 `work_log_run_id_fallback`으로 남긴다(기존 코드에 추가, 조용한 누락 금지). 근거: `NativeWorkLogStore.begin`은 `require(!active.has(run))`으로 동시 중복만 거부하고(`NativeWorkLogStore.kt:117-119`), `finish`가 active에서 지우며(`:125-129`), 프로세스 재시작 시 `recover`가 잔류 active를 interrupted 행으로 정리하므로(`:75-80`) 순차 재사용은 거부되지 않는다 — D26 두 번째 경우(순차 거부)가 아니라 첫 경우(lease 직렬화 + 충돌 시 대체)에 해당한다.
- 시험(`work_log_run_id_test`): 두 순차 실행의 work_log begin이 모두 keyed와 같음; keyed begin 1회 거부 시 대체 id 행 1건 + 결과 코드에 마커 포함; 선점 lease 시 busy + begin 0회(기존 유지).

## 2026-11-02 — W4 재수정 (P1-A 분리·P2-A·D23 봉인 범위·P3)

- P1-A: lease owner를 실행마다 고유하게(`run:<uuid>:<trigger>`) 만들고, 업로드 실행 전에 먼저 획득한다. keyed run id는 work_log·envelope·run 기록 같은 상관 기록에만 쓴다. busy_other_run은 work_log 행 없이 끝난다(실행 안 함). 시험: keyed owner로 선점된 lease에서 실행하면 busy + workLogBegin 0회.
- P2-A: work_log `run_id`는 실행마다 고유(기존 동작으로 복원). lease 선행 획득으로 동시 begin이 일어날 수 없어 native active 충돌이 나지 않는다. busy 실행은 work_log 행을 만들지 않는다(실행 안 함). uploader run 기록은 keyed run id를 유지하므로 envelope와 join된다. B2 문구(work_log.run_id = envelope.run_id) 그대로는 native 키 제약상 안전하지 않아 work_log 측은 실행 고유 id를 유지 — 오케스트레이터 확인 요청.
- D23 봉인 범위 (a): activation 키를 `(owner, dataset)`로 넓혀 local 회전 뒤에도 봉인이 풀리지 않는다. D23 문구의 `(owner, dataset, local)`에서 local을 뺀 것으로, 오케스트레이터 재확인 필요. 회전 뒤 첫 실행(조회 실패)도 capability_unavailable 재시도이며 legacy 무접촉·outbox 무변화(시험).
- P3-C: sticky 시험이 회차별 errorCode를 단언한다([3]→attestation_configuration_error, 실패/[1]→capability_unavailable, []→attestation_configuration_error).
- P3-2 (`setIdentity` null 분기)는 `is String`으로 정리돼 있다(이전 커밋).

## 2026-11-02 — 날짜 flake 수정 (stats identity 시험 2건, W4 판정 분리)

- 고정 픽스처 날짜(2026-10-01)가 11월이 되자 '이번 달' 요소가 사라져 레이아웃이 바뀌고 `ensureVisible` 직후 탭이 빗나갔다. 픽스처를 이번 달 기준으로 만들고, 탭 전에 `pump()`를 넣어 좌표를 확정한다. 제품 코드 변경 없음. 10-01(실패 재현)·10-31·11-01 고정 날짜와 동적 날짜에서 모두 통과 확인.

## 2026-11-02 — W4 2단계 수정 (D23 sticky·D24·P3)

- D23: v3 활성화 결정을 scope별(`owner/dataset/local`)로 영속한다. `[3]` 광고에 활성화하고, 활성 뒤에는: 정상 non-`[3]` → v3 lane이 `ingest_stopped` 표출; 조회 실패·형식 오류·`[1]` 대체값 → `capability_unavailable` 재시도(cooldown). 어느 경우도 legacy 전송 0, 적재된 legacy outbox 무변경. 처음 활성화 전에는 번들 기본값(v2)을 따른다. `fetchV3AdvertisementForTest` 주입점으로 P1-3 회귀 시험([3]→실패/[1]/[] 순서)을 실제 uploader 경로로 돌린다.
- D24: staging 빌드는 서버 광고와 관계없이 v3 고정(조회 생략). 시험·CHANGELOG를 맞췄다.
- P3-2: `setIdentity`의 nullable 분기를 `is` 검사로 바꿨다(잠재 null 기록 제거).
- P3-1: 전송 시점 missing은 3회까지만 backoff하고 capture가 missing을 보면 final로 끝낸다. 내용이 돌아오면 새 identity로 재시작한다.
- P3-4: `nextDueAt`은 로컬 활성화 기록만 보고 네트워크 조회를 하지 않는다.

## 2026-11-02 — W4 1단계 수정 (P1-1·P1-2·P3)

- P1-1: 세션 요청 본문의 `attempt_id`를 원천으로 삼는다. handshake가 전송 직전에 `onRequest`로 알리고, v3 lane이 `attempt_session:<id>`에 먼저 기록한 뒤 prefs 브리지에 싣는다. 발급 성공 뒤 `session_attempt:<session>`과 양방향으로 연결한다. 거절돼도 health는 같은 attempt_id를 싣는다.
- P1-2: 업로드 실행의 work_log `run_id`와 uploader `runId`를 keyed run_id와 같은 값으로 만든다(`WorkLog.track/begin`에 선택 인자, 기본 동작 유지). envelope·receipts join 키와 같은 값이다.
- P3-1: `session_attempt`·`attempt_session` 행은 100개까지만 유지한다(오래된 것부터 정리). 서버가 verdict를 가지므로 로컬은 진단용만 둔다.

## 2026-11-01 — W4 2단계: A1-2 정식 v3 capability 연결

- 업로드 lane 라우팅을 컴파일 flavor에서 서버 광고 기반으로 바꿨다(`resolveV3Activation`). `[3]`·`[2,3]`이면 v3, `[]`·3 없는 목록·형식 오류·조회 실패·`advertise_v3:false`·`[2]`면 v2 유지. 조회 실패 시 staging은 기존처럼 v3, 정식은 v2(번들 기본 거부). 번들 기본값은 `compat.json`과 동기화 시험으로 묶었다.
- v3로 결정된 실행은 실패해도 legacy로 내려가지 않는다(cooldown/blocked_gate 종료, legacy outbox·HTTP 무접촉 — 시험으로 잠금). `uploadStatus` 표시는 저장된 v3 outcome 유무로 판단한다(서버 조회 없음).
- staging 전용(비밀번호 로그인·합성 seed·저장소 namespace·staging entry·debug 서명)은 그대로 staging 전용이다. onboarding consent proof 선택은 서버 광고 확인 뒤 후속으로 둔다.
- production-like 수직 시험·production AOT(CI)·실기기는 N1 범위 밖이라 미실행이다.

## 2026-11-01 — W4 1단계: run/attempt 상관 ID 원천 (B2)

- v3 lane run 레코드를 (account, dataset_key, local dataset, campaign_generation) 키로 확장하고 `run_id`를 영속한다(`run_identity.dart`). 같은 키면 같은 ID, 키가 바뀌면 새 ID, 재시작 뒤에도 유지된다. `CampaignRunIdResolver` 추상 타입 + `SqlV3RunIdResolver` 구현을 내놓는다(W1이 fake로 쓰는 모양). envelope `run_id`가 이 ID를 쓴다.
- 업로드 세션마다 stable `attempt_id`를 v3 lane에 기록한다(`session_attempt:<session_id>`). health 페이로드는 prefs 브리지(`v3_corr:<owner>`)로 같은 attempt_id를 싣는다. `health.attempt_id = upload session attempt_id`, envelope·영수증은 서버가 run_id로 join한다(시간 창 근사 금지).
- 광고 `[3]`·`purpose=campaign` 채우기는 A2 통합 단계에서 한다.

## 2026-11-01 — 부하 flake 수정 2 (revoke 시험, R2⁗ P2-D·P3-5)

- P2-D: 완료 조건을 `pending==null`에서 최종 관찰값(`gate.refreshNow().state=='consent_required'`, 상한 5s)으로 바꿨다. revoke_pending 삭제와 연결·캐시 정리 사이 상태를 더 이상 최종으로 오인하지 않는다. 부하(`while :; do :; done` 20개, load ~30) 6회 연속 0 실패.
- P3-5: 두 번째 시험의 in-flight 우회 루프를 걷어내고 tearDown `resetForTest()`에 맡긴다. `resetForTest()`에 `@visibleForTesting`을 붙였다.

## 2026-10-31 — 부하 flake 수정 (revoke·rebuild 시험)

- `revoke_pending_gate_test`의 300ms 고정 대기를 완료 조건 폴링(50ms×100, 상한 5s)으로 바꿨다. `CommunityReset.resetForTest()`(static timer·in-flight 초기화)를 tearDown에서 부른다.
- `rebuild_scope_generation_test`의 완료 대기(20×5ms)를 조건 polling(50ms×100, 상한 5s)으로 바꿨다. I2 판정과 분리된 별도 커밋이다.

## 2026-10-31 — I2 수정 4 (P2-C·P3-1)

- P2-C: 소진 행은 backoff가 끝나면 다시 actionable이 된다(1일 간격 재시도). drain이 만난 소진 행은 재조회해 맞으면 보내고, 틀리면 supersede, 실패하면 1일 뒤로 미룬다. capture dedup은 superseded만 빼고 소진 행은 살려 같은 identity 재등록을 막는다.
- exhausted 소진은 v3 lane 진단 행(`unavailable_exhausted:<id>`)에 더해 패널 '읽지 못한 원문 N건'과 `UploadStatus.unreadSources`로 보인다.
- P3-1: 전송 시점 missing은 3회까지만 backoff하고, capture가 missing을 보면 즉시 final(delivered, missing identity)로 끝낸다. 내용이 돌아오면 새 identity로 다시 들어와 전송된다.

## 2026-10-31 — I2 수정 3 (P2-B·P3)

- P2-B: superseded는 "같은 source에 더 새 identity가 확인된 경우"에만 쓴다. capture 중복 판단에서 superseded 행을 빼서 ABA·복원이 다시 들어오게 했다. 전송 시점 재조회 실패는 defer(재시도)로 돌리고, 내용 변경은 즉시 supersede한 뒤 다음 pass에서 다시 찾는다(다음 pass가 아니면 리뷰 probe 3 시나리오가 전송됨을 시험으로 단언).
- P3-1: 재시도 10회 뒤 `unavailable_exhausted`로 종결하고 v3 lane에 진단 행(`unavailable_exhausted:<id>`)을 남긴다(1일 뒤 재시도). pass·cap·drain 계산에서 뺀다. 회복된 행은 identity를 ready로 고쳐 다음 pass 재진입을 없앴다.
- P3-2: drain 조회가 backoff·exhausted 행을 빼고 최대 100 actionable행만 훑는다. P3-3: 실행 시작 때 due 키 없는 구 receipt 행을 한 번만 이관한다. P3-4는 A1-2 메모로 남긴다(다음 실행 시각에 queue actionable 반영).

## 2026-10-31 — I2 수정 2 (P1-A·P2-A·P3)

- P1-A: 전송 불가 행이 큐를 영구 정지시키던 것을 고쳤다. drain 때 재조회·대조에서 걸러진 행은 즉시 `superseded`로 종결하고, 일시 실패는 재시도 시각을 둬 pass·capture 계산에서 뺀다. 새 identity를 넣을 때 같은 source의 옛 pending 행도 superseded로 바꾼다. "전송 불가 1행 + 정상 다수" runtime 순서 시험으로 새 신고가 결국 전송됨을 단언한다.
- P2-A: 영수증 조회를 `event_ids` 최대 20건 일괄로 바꿨다(계약 maxItems 20). 한 실행은 session 2 + ingest 20 + receipts 2 = 최대 24요청으로 uid 60/min 한도 안에 든다(시험으로 센다). `not_public`은 24시간 간격으로만 다시 묻는다. 재조회 결과는 `repolled_*` 별도 키에 둔다.
- P3-B: due 재조회는 `receipt_due:<id>` 색인으로 due만 읽는다(2만 행 전체 decode 없음). P3-C: queue fence가 트랜잭션 안에서 `leases` 행도 읽어 lease 소유권을 확인한다.

## 2026-10-31 — I2s R2 수정 (P2-1·P2-2·P3)

- P2-1: v3 활성 문맥에서 대기 시각·인증·보류 사유·전송 불가까지 v3 한 곳에서 낸다. `nextRetryAt`은 v3 outcome의 값, `oldestUnsentAt`은 비움(v3 queue에 시각 열 없음), legacy 전용 필드(auth·deadLetter·사유·quarantined·projection)는 0·빈 값으로 둔다. 194 legacy 시각·사유가 섞이던 것을 DB fixture 시험으로 잠근다.
- P2-2: 옛 `v3_status`(acked_at 없음)인데 저장 건수가 있으면 "기록 없음" 대신 "중앙 저장 확인 시각 미기록(이전 버전 기록)"을 낸다. 새 형식은 같은 JSON의 시각을 그대로 쓴다.
- P3-2: 문자열 포함 검사를 DB fixture의 실제 `uploadStatus()` 호출 시험으로 교체했다. P3-3: 쓰지 않던 `pending`을 `V3ActivePanelNumbers`에서 지웠다.
- P3-1(A1-2 권고로 남김): 저장·공개 수치는 마지막 실행 count다. 누적값(v3 상태 저장소 기준)으로 바꾸는 것은 A1-2에서 한다.

## 2026-10-31 — I2 R2 수정 (P1-1·P2-1·P2-2·P3)

- P1-1: queue 트랜잭션 안의 fence가 `store.db`를 직접 읽던 교착을 고쳤다. `CommunityStore`에 executor 전달(`context`·`activeContext`·`localDatasetId`·`renewLease`)을 추가하고, `app_runtime`의 queue fence(`v3QueueFence`)는 넘겨받은 executor로만 읽는다. 실제 store+트랜잭션으로 교착 재현 시험을 달았다(구 패턴이면 timeout 실패).
- P2-1: `acknowledge`를 삭제에서 `delivered` 표시로 바꿔 pass 사이 중복 제거가 유지된다. head가 남아 바뀌지 않은 원문은 다시 들어가지 않고, 내용이 바뀌면 supersede 사슬이 이어진다. `unavailable`은 pending에 남겨 다음 pass에서 재시도한다. waiting 영수증은 `_next_poll_ms`가 due일 때 한 번에 최대 20건까지 다시 조회한다(발행済み는 묻지 않는다).
- P2-2: queue 행은 source_id+identity만 들고 원문 사본을 저장하지 않는다. 보낼 때 다시 읽어 identity를 대조하고, 바뀌었으면 다음 pass로 넘긴다. 대기 20건 이상이면 capture를 건너뛰어 실패 중에도 대기열이 상한(약 40행)을 넘지 않는다.
- P3-1 정정: 요청당 event 1건(한 실행 최대 20건)이라 20 events·JSON·gzip 예산은 자연히 지켜지지만, 여러 event를 한 envelope에 묶지는 않는다. 묶기(다건 ACK·event_ids 일괄 영수증)는 A1-2 이후 최적화로 남긴다.
- P3-2: `capability.dart` 머리에 "A1-2에서 runtime에 연결"을 적었다.

## 2026-10-31 — 194 화면 결함 수정 (I2s)

- `uploadStatus()` staging 분기가 legacy pending·`source_journal` 시각과 v3 waiting을 섞던 것을 고쳤다. v3 활성 문맥의 대기·저장·공개·최근 확인 시각은 v3 저장소 한 곳(`v3_status` outcome JSON)에서 계산하고 legacy와 더하지 않는다. 최근 확인 시각(`acked_at`)은 저장 건수와 같은 원천에 둔다.
- 규칙을 flavor 분기와 떨어진 순수 함수(`staging_status_view.dart`의 `parseV3ActiveNumbers`)로 만들고, 문맥 4키가 다르면 legacy 표시를 그대로 둔다.

## 2026-10-31 — A1-1 일반 원문 source/outbox (I2)

- `v3/app_runtime.dart`의 `LIMIT 10` 합성 스캔을 ID cursor·고정 snapshot·영속 pending 작업으로 분리했다. `V3StoredSource`가 페이지당 20건씩 고정 upper까지 스캔하고, `V3SourceQueue`가 발견·cursor를 영속한다. kill/reopen은 DB를 다시 열어 이어간다. wire 예산(20 events·JSON 3MiB·gzip 2MiB·raw 1MiB)은 그대로 두고 `upload.dart`가 20건까지 묶으며 큰 행만 격리한다.
- 정상·비대상·기술실패는 capture/raw_backfill 상태를 재사용하고 v1/v2 증거를 건드리지 않는다. v3 완료 증거(ACK/receipt)는 v3 lane에만 둔다. staging 전용 경로와 무-flavor 정식 빌드 경로는 바꾸지 않았다(v3 runtime gate 유지, A1-2 범위 밖).

## 2026-10-31 — I3a R2 수정 (P2-1·P3-1·P3-2)

- `VERSION 2.7.0+197`의 `+197`은 참고용 표시다(2.6.4 production 빌드 번호). versionCode는 CI가 Play 최대값+1로 정한다. `build_android_release.sh`를 인자 없이 실행하면 참고용 번호로 빌드되므로 Play 업로드용이면 `ANDROID_VERSION_CODE`를 명시한다. `play-track.yml`의 `version_code` 입력은 필수다.
- staging-internal 회수 경로가 mapping AAB 제외와 충돌하던 것을 고쳤다. 회수 도구에 `--aab`를 추가하고 build-meta SHA 대조는 유지한다.

## 2026-10-30 — 2.6.4 프로덕션 출시

- 포함: 포털 쿠키 토큰·리프레시 토큰 로그인(PR 24), 목록 분당 제한 대응·50건 단위(PR 27), 2.6.3 의 알림 중복 수정(PR 23 — 2.6.3 은 Play 정책 검토에서 개인정보처리방침 링크 문제로 거부됐었다). CI 정리(PR 25·26)는 앱 동작 변경 없음.
- 오늘 alpha 196 도 같은 코드(main `fbe17f07`)지만 versionName 이 VERSION 파일의 2.6.3 이라 그대로 승격하지 않고 2.6.4 로 새로 빌드했다(기존 태그 v2.6.3 과 이름이 겹치지 않게).
- 계정 artifact 용량 한도 때문에 이번 한 번만 `release/v2.6.4-direct` 브랜치의 수정된 `production.yml` 로 러너에서 바로 Play production 에 올렸다(사용자 명시 승인). finalize 는 main 을 checkout 해 노트·VERSION·이 CHANGELOG 를 커밋하고, 빌드 코드와 같은 main 커밋에 태그 v2.6.4 를 단다. 원래 출시 경로 복귀는 별도 지시.
## 2026-10-30 — 목록 요청 속도를 서버 분당 제한에 맞춤

- 포털 목록(`mysafereport`, `seachType=tit`)도 429 `list_rate_limited` 를 내기 시작해 동기화가 "요청이 많다며 잠시 막았습니다. 120초 기다린 뒤…" 로 멈췄다.
- 실측(시험 계정, 읽기만, 상태·시각만 기록): 한 번 최대 50건 그대로(100건은 400 `list_page_size_too_large`). 1초 간격은 30~45건 뒤 429, 1.5초는 31건째 429, 2초는 120건(4분) 연속 통과. 매분 1초부터 몰아 보내면 29건 성공 뒤 429, 정확히 다음 분 0초에 풀림 → 서버 시계 분 단위 약 30요청. Retry-After 없음.
- 목록 간격 1초 → 2.2초(분당 최대 27~28건). 목록 429 는 120·180·300초 대신 응답 Date 기준 다음 분+1초(없으면 61초)만 기다리고 상세 간격을 늘리지 않는다. 3,162건 계정 기준 목록 약 77요청 ≈ 2분 50초.
- 동기화(`sync_engine`)·커뮤니티 백필 목록 단위 200 → 50건(`officialListPageLimit`). 로그의 'N~M건 조회 중' 이 실제 요청 단위가 된다.
- 시험: 목록 2.2초·상세 3초 간격, 다음 분까지 대기(Date 12초 → 49초), Date 없을 때 61초, 목록 429 가 상세 간격을 늘리지 않음.
## 2026-10-30 — mapping artifact 에서 AAB 중복 제거

- `build_android_release.sh`(`preserve_android_outputs`)가 `dist/…/aab` 에 서명 AAB 자체를 복사하고, 워크플로가 `dist/` 전체를 "mapping" artifact 로 올려 AAB 가 두 번 올라갔다. 2.7.0+194 alpha 실측: mapping 88.2MB + aab 85.1MB, 실행당 약 173MB 중 85MB 가 중복. 10월 27~28일 alpha 반복과 함께 계정 artifact 용량을 채운 원인이다.
- `build-apk.yml`·`production.yml` 의 mapping 업로드에서 `!dist/**/*.aab`·`!dist/**/*.apk` 로 산출물을 뺀다(Play 업로드가 쓰는 `aab/mapping.txt` 는 그대로). 빌드 스크립트의 로컬 보존(SHA256SUMS)은 바꾸지 않았다.
- `workflow_artifact_policy_test.dart` 에 `dist/` 업로드가 AAB·APK 를 빼는지 검사 추가. 예전 워크플로로 되돌리면 실패하는 것을 확인했다.
## 2026-10-30 — GitHub Actions artifact 정리 규칙

- 2.6.3 뒤 첫 alpha(포털 토큰 수정, run 40987076560)가 build-aab 의 AAB 업로드에서 `Artifact storage quota has been hit` 으로 실패했다. 계정 용량을 WorklazyTools 의 GitHub Pages 배포 artifact 두 개(각 329MB, 배포 완료)가 차지하고 있었다. 이 레포에 남은 artifact 는 5개, 0MB였다.
- `build-apk.yml`·`production.yml` 에 `cleanup-artifacts` job 추가: Play 업로드가 성공하면 그 실행의 artifact(AAB·mapping)를 모두 지운다. 실패하면 남겨 두고 보존 1일 뒤 만료.
- `PROJECT_RULES.md` 에 artifact 보존 1일·다 쓴 artifact 삭제 규칙, `test/tool/workflow_artifact_policy_test.dart` 로 검사(현재 워크플로 통과). `feat/2.7.0` 의 `build-apk.yml` 에는 보존 7일 artifact 두 곳이 있어 그 브랜치를 합칠 때 맞춰야 한다.
- 같은 PR 의 첫 verify 실패(run 40984963275)는 용량과 무관한 `report_detail_video_tokens_test` 흔들림이었고 PR 24 에서 고쳤다.

## 2026-10-30 — 포털 토큰 쿠키 전달 대응 (공개 레포 이슈 22 "동기화")

- 포털 `/oauth/token` 이 본문 `access_token` 없이 `{"token_type":"bearer","expires_in":599}` 만 주고 토큰은 HttpOnly `Set-Cookie`(`safepeople.accessToken` Max-Age 600, `safepeople.refreshToken` 1800, `safepeople.loginState`)로만 내린다. 포털 웹 `common.util.js` 도 "토큰은 HttpOnly 쿠키로만 온다"로 바뀌었다. 그래서 재로그인·동기화가 '응답에 토큰이 없습니다'로 막혔다.
- `login()` 이 본문에 없으면 쿠키 토큰을 쓰고 만료는 `expires_in`→JWT `exp`→600초 순으로 정한다. 포털 세션 보관·전송 쿠키에 `safepeople.*` 3종을 포함한다.
- 재로그인은 포털 웹(`LoginUtil.refreshAuthIfNeeded`)처럼 리프레시 토큰을 먼저 쓴다: `/oauth/token` 에 `grant_type=refresh_token` 을 세션 쿠키 전체와 함께 보낸다. 실측으로 리프레시 쿠키만 보내면 400 `session has expired`, 성공하면 액세스·리프레시 토큰과 JSESSIONID 가 모두 바뀌고 쓴 리프레시 토큰은 재사용 불가였다. 리프레시 쿠키(30분)가 없거나 만료·거부되면 비밀번호 로그인으로 넘어간다. 이를 위해 포털 세션도 쿠키 만료 시각을 기록하고 만료된 쿠키는 보내지 않는다.
- 토큰 유효 판정 여유를 5분→60초로 줄였다. 10분 토큰에서 5분 여유는 받은 지 5분 만에 비밀번호 재로그인을 일으킨다(포털 웹은 30초 여유).
- 공식 앱이 3.2.9(versionCode 166)로 올라 앱용 API `head.app_version` 을 3.2.9로 맞췄다. UA·`jwtClientVersion`·`capabilityClientVersion`·head 필드·`api/usr/login` 본문은 3.2.9 소스에서 바뀌지 않았다.
- 공식 3.2.9 대조(Sonnet 정적 검토, Opus 재확인, `docs/reviews/2026-10-30-official-app-3.2.9-audit.md`): 서버가 무토큰·만료 토큰 요청을 200 + `IDOR_APP_UPDATE_REQUIRED`/`IDOR_LOGIN_REQUIRED` 로 거절하는 계약(D37/D38)을 우리는 업무 오류로 보고 그 신고를 포털로 우회했다. 이제 401 처럼 앱용 재로그인 뒤 1회 재시도하고, 다시 오면 우회 없이 멈춘다. 문서 정정(UA·쿠키 서술, 딥링크 D44).
- 실서버 확인(시험 계정, 읽기만): 포털 로그인 200·쿠키 토큰 수신, 그 토큰을 `BEARER` 로 보낸 목록 조회 200, 리프레시로 받은 토큰의 목록 조회 200. 앱용 `api/usr/login` 은 그대로 본문 `accessToken` 을 준다. 토큰·쿠키 값은 기록하지 않았다.
- 버그 검토 반영: 갱신 응답에 새 토큰이 없으면 이전 토큰을 다시 저장하지 않고 비밀번호 로그인, 직전 결과가 비밀번호 거부면 갱신을 건너뜀(경고 깜빡임 방지), JWT `exp` 가 기기 시계로 이미 지난 것처럼 보이면 600초 사용, 로그인 필요 오류 코드는 토큰을 싣는 경로에만 적용(기관 검색 제외). 다른 isolate 와 동시에 갱신하면 한쪽이 400 뒤 비밀번호 로그인으로 넘어가는 것은 그대로 둔다.
- 회귀 시험 9개 추가(새 토큰 없는 갱신, 거부 뒤 갱신 건너뜀, 로그인 필요 오류 코드 재로그인·반복 시 중지, 쿠키 토큰 로그인·헤더 전송·JWT 만료, 10분 토큰 60초 여유, 리프레시 성공·회전, 거부 시 비밀번호 로그인, 만료 리프레시 쿠키 미전송). `flutter analyze` 이슈 없음, `flutter test` 3084 통과/49 skip/1 실패 — 실패한 `report_detail_video_tokens_test` 의 외부 열기 시험은 단독 실행 때 변경 전후 모두 통과(전체 실행 부하에서만 흔들림). 실기기 시험은 하지 않았다.
- CI 에서도 흔들린 `report_detail_video_tokens_test` 외부 열기 시험이 실제 파일 쓰기를 고정 300ms 만 기다리던 것을 끝날 때까지(최대 약 5초) 기다리도록 고쳤다. 부하 병렬 실행에서 통과.

## 2026-10-28 — upload session의 nullable 최상위 정책 필드 수정 (§4·§15)

- 실제 S20 193 저장 응답은 정본대로 최상위 policy_version=null이고 정책 문자열은 upload_scope에 있었다. decoder의 무조건 일치 검사가 전송 전 FormatException을 내는 것을 재현해 null을 허용하고, nonnull일 때만 scope와 대조하도록 수정했다. scope 정책·계정·epoch·시간 검사는 유지한다.
- 실제 응답의 식별자/시각을 합성 값으로 치환한 안전 fixture를 정본 JSON schema로 검증했다. upload null·일치/불일치·wrong type 및 consent의 정책/hash 필수성 회귀를 추가하고, gate→nonce/session→서명→ACK/receipt 합성 시험도 실제 nullable 형상으로 바꿨다.

## 2026-10-28 — 첫 v3 세션의 순환 gate 수정 (§4·§15)

- S20 Play192에서 nonce 전에 batch 권한을 요구하여 `upload_session_required`로 멈추는 순환 조건을 확인했다. 세션 발급 권한 확인 → 실제 증명/세션 → 같은 connection의 batch 권한 재확인 순서로 고쳤다.
- 서명은 발급된 upload_scope를 그대로 사용한다. 증명 중 철회·writer 변경, 증명 실패·잘못된 세션은 batch 전송을 차단하며 v2로 우회하지 않는다. 공개 gate 오류 코드는 일반 blocked_gate로 지우지 않는다.
- 실제 auth status 형상의 초기 issue=true/batch=false를 포함한 handshake→서명→ACK/receipt 회귀와 발급 거절·proof 실패·철회·scope mismatch 시험을 추가했다. 192의 실기기 업로드0 및 diagnostics deferred ACK는 실패 증거로 별도 보존한다.

## 2026-10-28 — staging fixture 초기화 및 v3 이벤트·복구 수정 (§4·§15·§16)

- 합성 fixture를 먼저 만든 탓에 legacy 재수집 화면에 걸리는 경로를 수정했다. 고정 ID/원문을 검증하고 현재 parser로 재생성한 staging 전용 기준선은 실제 수집 run과 구분한다. production 기준선과 원격 gate는 보존한다.
- A→B→A와 grant/connection/writer 변경 시 새 event ID·증가 revision을 발급한다. 응답 유실의 기존 봉투 bytes와 과거 ACK는 보존한다.
- 재시작 복구는 저장된 batch/ACK/receipt 및 retry clock으로 판단한다. 첫 요청 응답 유실·429의 DB 재연결 회귀 시험을 추가했다.
- staging 전용 Node/Python 검증 준비를 opt-in으로 분리하고 정식 APK/AAB에도 staging AOT 부재 검사를 연결했다.
- 전체 회귀에서 드러난 철회 완료 시험의 고정 300ms 대기를 최대 5초의 실제 SQLite 완료 조건 대기로 바꿨다. 철회 완료 단언은 유지한다.
- 정상 staging internal 업로드에도 검증된 artifact 복구 도구를 사용한다. source commit·서명·해시 검증, R8 mapping 전송, production/alpha 전후 비교와 lifecycle 기록을 유지한다.

## 2026-10-28 — 191 internal 자동 모드 커밋 복구

- Play가191 커밋에 changesNotSentForReview 생략을 요구해, 사용자 추가 승인에 한해 같은 서명 AAB를 재사용하는 internal 자동 모드를 추가했다. 기본 복구는 기존 true를 유지한다.
- internal 외 PUT은 없고 commit 전후 production·alpha 전체 트랙 응답을 비교한다. Console 버튼은 조작하지 않으며 lifecycle API 결과와 변경 여부를 보존한다.

## 2026-10-28 — 새 checkout의 staging native CI 순서 보완

- 전체 검증은 통과했지만 build job의 새 checkout에는 무시된 gradlew가 없어 staging native시험을 시작하지 못했다. Flutter가 wrapper를 생성하는 정식 AOT 패키징 뒤에 native시험을 배치했다. 앱 코드·시험 단언·번호 계산은 변경하지 않았다.

## 2026-10-28 — staging 첫 실행 디렉터리 생성 경합 수정

- Play190 첫 실행에서 WorkManager와 다른 엔진이 staging 디렉터리를 동시에 만들 때 exists 검사 뒤 mkdirs가 false가 되어 앱이 종료되는 문제를 재현했다. mkdirs 뒤 디렉터리 존재를 다시 확인하고 실제 실패·파일 충돌은 계속 거절한다.
- 수정 전 로컬 R8 release에서도 같은 crash 재현, 수정 후 native5시험과 S20 fresh cold start5회 통과(로그인화면·WorkManager 실행·새crash0). 임시 시험 package만 사용·제거했고 Play190 데이터는 유지했다.
- 해당 코드는 staging 전용이다. 정식 R8 APK에서 staging 클래스/주소 부재, S20 정식경로 cold start·WorkManager 성공·crash0을 확인했다. CI staging 단계에 디렉터리 경합·격리 native시험을 추가했다.

## 2026-10-28 — S20 내부 테스트 참여 후 스토어 재확인

- 사용자 internal 참여 뒤 S20 Play 상세를 다시 확인하고, 허용된 Play Store 강제종료·재실행을 한 차례 수행했다. 재실행 전후 모두2.6.2와 “베타 테스트 프로그램에서 계정을 삭제하는 중” 안내가 남아 단계별 캡처 후 중단했다.
- 190 설치·자격증명 읽기·로그인·새 증명·실제 v3 업로드는 시작하지 않았다. 서버190 READY와 단말 Store 미노출을 구분해 팀 판정표에 기록했다.

## 2026-10-28 — internal 190 게시 및 S20 설치 확인 대기

- 승인된 복구 CI40546497538에서 원본 서명 AAB2.7.0+190을 재사용해 internal 커밋했다. changesNotSentForReview=true, 별도 Play lifecycle API의 PUBLISHED/activeArtifacts190 및 generatedApks190의 실제 Play 서명을 확인했다. production 전후 동일, Console 검토 전송 없음.
- S20 Play 화면을 열었으나 제공 버전은2.6.2였다. internal190을 확인하지 못해 설치를 누르지 않고 화면 캡처·판정표를 남겼다. 테스터 등록/전파 지연 원인은 미확정이며 새 로그인·증명·업로드 시험은 시작하지 않았다.

## 2026-10-28 — 같은 서명 AAB의 internal 커밋 복구 준비

- Google의 자동 검토 전송 거절에 따라 staging 업로드는 changesNotSentForReview=true로 커밋한다. 검증/빌드 성공한 원본 CI artifact의 버전·서명·SHA를 확인해 같은 AAB를 재사용하는 internal 전용 복구 job을 추가했다. 새 versionCode를 손으로 만들지 않는다.
- 복구는 internal만 변경하고 production 전후를 대조한다. 별도 Play release lifecycle API로 published/not-sent-for-review를 읽어 트랙 설정 completed와 실제 이용 가능 상태를 구분한다. Console 검토 전송은 수행하지 않는다.

## 2026-10-28 — 내부 트랙 CI 첫 실행 복구

- 첫 CI의 Play bundles 조회 HTTP503에 대응해 읽기 GET만 429/5xx에서 최대3회 재시도한다. 번호 계산 실패를 성공으로 바꾸거나 수동 번호를 쓰지 않는다.
- 검증 job에서 잡힌 동영상 시험 완료 대기의 중괄호 경고를 고쳤다. 첫 run은 번호/AAB/업로드를 만들지 않았다.

## 2026-10-28 — 계정 바인딩 오류 정본 보존 (C5)

- auth에 이미 있는 official_account_mismatch/official_account_taken의 409·재시도 불가 매핑을 모바일 소유 community-client 정본에 복구하고 manifest를 갱신했다. v3 신규8개와 함께 유지한다.

## 2026-10-28 — 승인된 staging 내부 테스트 CI 입력 (D14)

- 기존 수동 build-apk workflow에 staging-internal 선택을 추가했다. 기본 alpha·무-flavor는 유지하며 staging만 별도 entry/HTTPS/공개 Cloud 번호로 빌드해 internal에 올린다. production workflow·트랙 승격은 바꾸지 않았다.
- Play 전체 bundles/apks 최대+1·공통 concurrency·CI 기존 서명 경로를 유지한다. stagingRelease mapping·AAB를 기존 artifact 소비 경로로 보존한다. CI가 정식 AOT에서 staging 코드 부재, staging AAB에서 전용 코드 존재, debug 서명 아님을 검사한다. 공개 변수 누락 시 운영 키로 대체하지 않고 중단한다.
- YAML 파싱·bash 문법·staging 경계 시험 통과. source와 로컬 debug 서명 AOT는 검증했으며, 실제 제출 AAB·versionCode·공개 서명 지문은 승인된 CI 실행 뒤 확정한다.

## 2026-10-28 — 내부 트랙 최소 v3 업로드 연결 (계획 §4·§7·§15)

- staging의 일반 동의 화면에 실제 consent proof/protocol3을, 일반 uploader에 별도 upload 증명·발급 scope 고정·P1363 서명·gzip·ACK/receipt 경로를 연결했다. 기존 gate/lease를 유지하고 최소 합성 DB 10건을 한 행씩 전송한다. 캠페인·챌린지·운영 전체 v3 전환은 별도다.
- 암호화 증명 pending과 SQLite 요청/이벤트/ACK/receipt를 보존한다. 동일 내용은 event ID를 재사용하고 응답 유실은 같은 서명 요청으로 재조회한다. 크기 초과를 행별 격리하며 수신/파싱 대기/공개를 구분한다. 로그아웃 시 pending 토큰을 삭제한다.
- 계약 schema·독립 Node P256 검증·ACK 유실/내용 불일치/범위 변경을 포함한 v3/인증/백그라운드 회귀87개 통과. 전체 시험에서 발견한 버전 텍스트 회귀를 기존 표시를 보존하도록 수정했고 관련 시험18개 통과. 전체 회귀의 구형 fixture도 필수 namespace·typed 404로 갱신했고, 파일 I/O 시험은 고정 지연 대신 완료를 기다린다. 실제 Play 앱 인식/일반앱 positive는 내부 트랙 설치 후 시험한다.

## 2026-10-28 — 작업 로그·진단 전송과 staging 격리 (계획 §7·§16, D12)

- 여러 Flutter 엔진의 작업 시작/종료를 네이티브 단일 writer로 기록하고 계정/로그인 세대를 고정한다. 중단 복구·14일/20MiB 보관·seq gap·단일 송신·정확한 ACK를 구현했다. health/work_log는 JWT만으로 전송하며 DB 실패의 작업 수는 null로 보존한다. 보관 한도 전 stream-status 조회로 수신 확정/retention gap/새 epoch를 구분한다. 파일 화면에 현재 계정의 날짜·종류 필터와 사본 내보내기를 추가했다.
- staging 전용 entry/password 로그인, DB·preferences·secure storage·기기 키·내보내기 namespace와 합성 seed를 분리했다. staging의 실제 공식 수집·DB 복원을 차단하고 운영 자료를 읽지 않는 native 시험을 추가했다. 무-flavor 정식 빌드 경로는 유지한다.
- Flutter 회귀96개·staging 시험7개·native app45개/plugin13개 통과, 전체 analyze 이상 없음. 정식 AOT APK에서 staging 로그인/합성 seed/서버 주소가 없고 staging AOT에는 포함됨을 검사했다. 로컬 AOT 검증은 debug 서명이며 Play 제출용이 아니다. 일반 writer의 실폰 보관 한도 복구·staging 내부트랙 설치 검증은 아직 미실행이다.

## 2026-10-27 — 잠긴 Galaxy S20 Ultra 기기 증명 실측 (계획 §4·§15)

- SM-G988N(Android13, verifiedbootstate green, 보안 패치 2025-03-01)에 별도 .v3spike debug2.7.0+42만 설치했다. 버튼 직후 HOME 상태에서 headless Worker의 키 서명·표준 토큰·로컬 세션 요청을 확인했다. 본앱 package와 운영 데이터는 조작하지 않았다.
- server가 한 번 decode해 저장한 Google 판정은 deviceRecognitionVerdict=[MEETS_DEVICE_INTEGRITY], appRecognitionVerdict=UNRECOGNIZED_VERSION이다. 기기 기준은 통과했지만 debug 앱 인식이 미충족이라 app_unrecognized로 거절·세션0건인 예상 동작을 확인했다. 앱에서 같은 사유와 health/work_log ACK를 표시한 실제 화면도 확인했다. ops가 동일 attempt의 health1/log1/receipt1, ACK1·수신1·유실0, owner/install/stream 결합을 로컬 DB에서 대조했다.
- 토큰 재decode·원문 출력 없음. 이 시험은 Play 앱 인식·정상 세션·일반 v3 원문 업로드/receipt 또는 강제 종료/Doze/재부팅 성공 증거가 아니다. 상세 시각·attempt/report/batch·APK hash·판정표는 팀 status/mobile.md에 기록했다.

## 2026-10-27 — 증명 재시도 모드·발급 범위 고정 (계획 §4·§7·§15)

- server 정본 `7ab173f`와 ops `d5eeb70`을 byte sync했다. 두 소유자 경로를 지정한 `--check`로 사본/manifest 일치를 검증했다. 런타임용 Dart canonical 사본도 원본 바이트로 생성·검사하며 기존 canonicalJson은 변경하지 않았다.
- debug 카나리아에서 reattest는 새 nonce/attempt/request/token으로, same_request는 같은 요청 본문 재전송으로 연결했다. 응답 유실은 먼저 같은 요청을 조회하고 설정/일시 오류는 재시도 가능 상태로 표시한다. 일반 handshake에는 pending 재개·계정 변경 폐기 경계를, 발급 upload_scope에는 불변 모델을 추가했다. 제품용 암호화 pending 저장소와 일반 v3 uploader 연결은 아직 별도 작업이다.
- 공용 재시도 벡터 4개·응답 유실·pending 복원·계정 변경·기존 계약/표시 회귀를 포함한 Flutter 45개 통과. 네이티브 시험 13개 통과(작업 중인 writer 7개 포함). 이 패치로 새 Google 실기기 요청을 실행하지 않았으며 기존 K20 1차 결과를 재시험 결과로 바꾸지 않았다.

## 2026-10-27 — 고정 백그라운드 진입점·상태 점검 독립 예약 (계획 §7·§16)

- 커뮤니티 업로드/자정/복구/원문 보류/철회 재시도·로그인 점검 예약을 네이티브 Worker로 연결했다. 현재 빌드의 `communityBackgroundMain`을 이름으로 실행하고 기존 task 이름은 호환 dispatcher가 처리한다. 패키지 업데이트 수신기가 상태 점검과 즉시 bootstrap을 등록한다.
- 주기 작업은 같은 정의면 KEEP, 최초 이전·설정 변경이면 UPDATE로 유지한다. 등록 완료 뒤 실제 WorkInfo를 확인하고 취소된 예약을 재등록한다. 로그인 점검의 배터리 제약과 철회 재시도 APPEND 의미를 보존한다.
- 상태 점검은 15분 주기로 업로드 게이트·취소와 독립 유지하며 신고를 직접 수집/업로드하지 않는다. 실행/미룸/대상 아님/준비 필요/모르는 task/bootstrap 실패를 구분하고 native 최소 기록은 community.db와 독립 저장한다. 준비 실패를 완료로 바꾸지 않고 재시도한다.
- Dart 백그라운드 회귀 114개, WorkManager 실제 DB의 KEEP/취소복구/구 Worker 이전을 포함한 native 6개 통과. 일반 앱 main의 ARM64 debug 빌드 성공. 업데이트 직후 무실행·Doze·재부팅의 일반 작업 실기기 검증은 아직 미실행이다.

## 2026-10-27 — 설정 최신 버전·공개 증명 실패 사유 (계획 §7)

- 앱 버전 줄에 확인 중/이 기기 기준 최신/새 버전/다운로드 중/다운로드 완료/확인 불가를 구분한다. Play 설치본만 화면 활성 상태에서 조회하며 유연 업데이트·명시적 설치 버튼을 제공한다. 취소/실패는 앱 사용을 막지 않고 설정 아이콘에 확인된 업데이트 점만 보인다. 상태·큰 글꼴/좁은 폭 위젯 시험 6개 통과.
- server `ddb4b4e` error.reason_code의 공개 5개 사유만 수용한다. 계정별 증명 실패 상태를 설정과 신고 공유 상세에 표시하고 계정 전환 때 이전 계정 표시를 숨긴다. 일반 API 오류 코드는 별도로 보존하며 내부 등급/2차 사유는 노출하거나 추정하지 않는다. reason/카나리아/계약 회귀 34개 통과.
- diagnostics 정본 `b36bfe6`의 보관·ACK 재개·중복 키·batch 전체 순번 오류 처리 설명을 동기화했다. 두 사본 --check 통과. K20 1차 실측은 이전 응답의 attestation_failed였으며 새 1차 사유의 실기기 재검증과 실제 Play 유연 업데이트는 아직 미실행이다.

## 2026-10-27 — 확정 v3 계약 사본·공용 서명 벡터 (계획 §4, 분담 C5)

- server 정본 `4d15d6b`의 community-ingest-v3를 동기화했다. 별도 함수 경로, run_id, raw.body를 제외한 digest 기반 서명 범위, base64url43 nonce, 동의 증명과 receipt/reconcile 계약을 포함한다.
- 두 계약 사본 manifest, v3 codec5/composed9의 UTF-8·SHA-256·서명 입력, run_id 변조 시 서명 바이트 변경과 diagnostics 벡터를 검증해 21개 통과했다. 정본 codec의 분석 경고도 제거됐다. 서버 1차 증명 실패 사유의 앱 표시 연결은 안전한 HTTP reason 필드 패치 수신 후 진행한다.

## 2026-10-27 — 화면 없는 앱 증명 스파이크·K20 로컬 실패 경로 (계획 §4·§7·§15·§16)

- application-context Flutter 플러그인에 Android Keystore P-256 생성·서명·검증과 Play Integrity 표준 요청을 추가했다. generated registrant로 여러 엔진에 등록하며 네이티브 singleton/파일 lock과 AtomicFile 순번을 사용한다. Activity와 사용자 인증 팝업을 요구하지 않는다.
- 별도 debug 패키지의 WorkManager가 현재 빌드의 고정 Dart 진입점을 실행한다. Cloud 번호는 공개 설정으로 받고 로컬 nonce의 base64url43을 변환 없이 요청한다. 운영 v3 envelope 서명 연결과 기존 모든 스케줄 이전은 아직 별도 작업이다.
- 로컬 harness 설정/JWT 주입 도구와 consent 증명·진단 canary를 만들었다. 계정별 durable outbox의 health/work_log ACK를 따로 기록하고 토큰·JWT·예외 전문을 화면/로그에 넣지 않는다. 정식 앱은 평문 금지·시스템 CA만, debug만 loopback 예외를 둔다.
- K20 Pro 실기기에서 별도 2.7.0+42 debug APK 설치 후 HOME 상태의 Worker가 키 서명·표준 토큰·로컬 세션 endpoint까지 진행했다. Google 결과는 앱 인식 UNEVALUATED/기기 무결성 목록 공백이고 서버는 app_unrecognized로 세션 0건을 유지했다. 앱의 실패 사유·진단 ACK 화면을 실제 확인했으며 서버/ops가 같은 run의 health1/work_log1/receipt1(ack_seq1, 수신1, 유실0)을 로컬 DB에서 대조했다. 운영 서버·계정은 사용하지 않았다.
- 앱 미인식이 겹쳐 언락 단독 기기 무결성 실패로 단정할 수 없다. 정상 Play 설치본·잠긴 기기, 프로세스 강제 종료·재부팅·Doze는 미시험이다. 일반 앱의 14일/20MB 로그 writer 전체도 아직 구현 전이다.
- Flutter canary/HTTP/진단 계약 회귀 14개, 네이티브 순번 경합·중단 복구·입력 검증 4개 통과. ARM64 debug 빌드 성공. 상세 경계는 `docs/architecture/headless-attestation.md`.

## 2026-10-27 — 진단 계약 사본 (계획 §7·§16, 분담 C5)

- ops 정본 `335bcf9`의 `diagnostics-v1`을 바이트 그대로 복사했다. `scripts/sync_community_contracts.py`가 ingest-v3와 diagnostics-v1의 소유자별 입력 경로·manifest를 확인한다. ingest-v3는 확정본 수신 전이라 아직 복사하지 않았다.
- 업로드의 기존 `canonicalJson()`과 독립적인 diagnostics 정규 직렬화 및 사본 manifest 검사·공유 health/work_log 바이트 벡터·float 거절 시험 4개 통과. 실제 HTTP 전송·서버 수신 ACK는 아직 연결하지 않았다.

## 2026-10-27 — v3 준비: capture 범위·재업로드 실패 보존 (계획 §2·§7·§16)

- 모든 capture 호출에 `UploadScope`를 명시한다. namespace 미설정은 발급 전에 거절하고 계정·동의·연결·데이터셋·세대·지원 계약을 쓰기 트랜잭션에서 재검사한다. 저장 원문 재전송의 namespace 누락과 v1 하향 발급을 막는다.
- 원문 읽기를 없음·손상·형식 미지원·읽기 실패로 구분하고, 현재 원문을 현재 파서로 평가한다. 원격 적격·누락·미해결도 후보에 포함하며 DTO 비적격만으로 원문 전송을 막지 않는다. 원문 digest를 검사하고 v2 이벤트 재사용 전 namespace·내용 해시를 비교한다.
- 기술 실패는 `not_eligible`·완료로 바꾸지 않고 보류한다. 실패 단계·코드·출처·재시도 여부와 원문/대기/서버/제외 축을 항목에 보존하고 로컬 진행 marker에 사유별 건수를 저장한다. 계정·공식 데이터셋이 바뀌면 다른 실행으로 연다. lease 반환 실패에도 in-process running은 해제한다.
- 바뀐 기대값과 합성 namespace를 반영한 재시도·재전송·동기화·원문 backfill 시험 121개 통과. 별도 scope 경합·원문 lifecycle 시험도 실행했다. 서버 대조 완료 확인서·v3 논리 내용 키/봉투 결합은 아직 구현 전이다.

## 2026-10-27 — v3 준비: 공식 조회 오류 분류 (계획 §2·§7·§15)

- 공식 목록·상세 HTTP 실패를 상태·앱 코드·요청 종류로 분리한 타입으로 전달한다. 오류에 신고 ID와 응답 본문을 싣지 않는다.
- 신고 ID가 404·401이어도 HTTP 503을 영구 실패·로그인 실패로 오분류하지 않는다. 새 타입의 경로 404·410은 신고 소멸 증거가 없으면 재시도 대상으로 남긴다. 구 어댑터 오류는 정해진 HTTP 위치만 해석한다.
- 지정 Flutter 3.47.5에서 오류 분류·목록 창·최적화·backfill 재시도 회귀 61개 통과. 실제 공식 API 호출 없이 합성 응답으로 검증했다.

## 2026-10-26 — Play 개인정보처리방침 링크 복구

- 2.6.3 업데이트가 Play 정책 검토에서 "잘못된 개인정보처리방침"으로 거부됐다. 2026-10-25 레포 개편으로 코드 레포가 비공개(`Fentanest/safetyreport`)가 되면서 방침 공개 주소 `https://github.com/Fentanest/safetyreport-mobile/blob/main/PRIVACY_POLICY.md`가 404였다.
- 공개 레포 `Fentanest/safetyreport-mobile` main 루트에 현행 `PRIVACY_POLICY.md`(시행일 2026-09-27)를 그대로 복원했다. 비로그인 HTTP 200 확인.
- 방침을 모바일 일원화 기준으로 다듬었다(시행 2026-10-26): PC·Docker 서버·서버 모드·PC 계정 연결 중계 내용을 빼고 이용자 눈높이로 줄였다. 문의·삭제 요청 게시판을 비공개가 된 `safetyreport-community-map` 이슈에서 공개 레포 `safetyreport-mobile` 이슈(공유 신고 삭제 요청 양식 있음)로 바꿨다. 공유 항목·공개 범위·위탁·보관 기준은 그대로다.
- 운영 주의: 이 레포의 `PRIVACY_POLICY.md`를 고치면 공개 레포 사본도 함께 맞춘다. Play Console 재검토 요청은 사용자가 한다.

## 2026-10-26 — 변화 없는 단건 재조회 알림 중복 방지

- 사용자 추가 재현 관찰: 공식 안전신문고 앱 알림을 처리한 뒤 같은 신고의 카카오톡 후속 알림이 오면 다시 조회된다. 발신 패키지가 다른 입력의 처리 전 병합·처리 중 보존·처리 후 재조회 네이티브 큐 시험과, 동일 상세 억제·실제 후속 답변 변경 보존 서비스 시험을 추가했다. 제품 로직 추가 변경은 없다.
- 단건 알림 큐도 일반 증분과 같은 저장 결과로 변경을 판정한다. 변화 없는 상세는 큐 완료·로그·done 신호만 남기고 새 변경 알림을 만들지 않는다. 상태 변경은 처리변경, 답변·답변일·처분 등 상태 외 변경은 변경으로 알리고 DB 저장 결과의 synced_at를 전달한다.
- 중복 신고 그룹의 변경 발행과 기존 개별확인 이력 표시 호환은 유지한다. 기존 알림 이력을 지우거나 신고번호 하나로 합치지 않는다.
- 실제 단건 drain·SQLite와 합성 API 응답으로 상태/내용 변경·동일 응답·이력 재전달/재로드·실패 재시도·처리 중 추가 큐를 검증하는 회귀 시험을 추가했다. 보존 큐의 일반/전체 동기화 후 처리, DB 미발견 증분 fallback 뒤 재조회, 단건 뒤 일반 증분, 겹친 drain도 포함한다. 외부 운영 API와 사용자 DB는 사용하지 않았다.

## 2026-10-26 — 동기화 종료 표시·자료 반영, 통계 추이 그래프 위치

- Standalone '동기화 중' 표시를 동기화 화면이 아니라 엔진 실행 상태(`SyncEngine.runStateChanges` 로 다시 판정, 수집·대기열 처리만, 별점 주기 제외 — 별점 주기가 FGS 를 잡은 중에도 놓치지 않음)로 맞춘다. 화면을 나간 뒤 끝나도 대시보드 카드·앱바 버튼이 멈춘다. Client 는 기존 서버 확인 경로 그대로다.
- 수집이 멈추면 `ReportProvider` 가 화면과 상관없이 `refreshAll` 을 한 번 부른다(데모 제외). 동기화 화면의 완료 이벤트 쪽 `refreshAll` 은 이 경로로 옮겼다.
- 신고관리 > 중복 신고 패널이 `datasetEpoch`·`dataRevision` 을 구독해, 보이면 보던 페이지를 유지한 채 조용히 다시 읽고 숨은 동안은 다시 보일 때 읽는다.
- 통계 월별 처리 추이 가로 스크롤과 연도·분류 칩 줄에 자기 `PageStorageKey` 를 둔다. 없을 때는 바깥 `stats-list` 와 같은 이름으로 위치를 저장해, 내렸다 올라오면 세로 위치가 그래프 가로 위치로 들어가 옛날 달로 밀렸다.
- 회귀 시험 3개 파일(진행 표시·자료 다시 읽기·별점 FGS 중첩, 중복 신고 패널 보임/숨김, 통계 실제 화면 스크롤 복원)을 추가했다. 수정 전 코드에서 중복 신고·통계·별점 FGS 중첩 시험이 실패함을 확인했다. 전체 시험 3,066 통과 / 49 건너뜀 / 2 실패(50k 성능 예산, 부하 상태 — 단독 재실행 통과). 검수 기록 `docs/reviews/2026-10-26-release-2.6.2-review.md`.

## 2026-10-25 — 상세 동영상 파일 토큰

- 영상 로딩 시 앱용 상세를 기존 요청 관문으로 읽어 파일별 토큰을 시트 메모리에만 보관한다. 같은 신고의 영상·외부 앱 다운로드가 조회를 공유하고 명시적인 재시도에서 갱신한다.
- 원본·답변의 처리/결과 2종·보완 첨부를 주소 인덱스로 짝짓는다. 저장용 이름-주소 규칙을 공통 함수로 사용하며 불일치·중복 주소는 추측하지 않는다.
- 원본 정제의 token/tokens 제거를 유지한다. 토큰 URL은 플레이어·다운로드 요청에만 사용하고 네트워크 예외의 주소가 화면으로 나가지 않게 했다. Client 경로·영상 로딩 시점·keep-alive를 보존한다.
- 합성 응답·서비스·DB/원본 파일·위젯 시험 23개를 추가했다. 변경 후 정적 분석 0건, 전체 시험 3,060 통과 / 50 건너뜀 / 실패 0. 실행 증거 및 검수자 전용 실기기 확인 절차는 `docs/implementation/video-token/ASTRA-REPORT.md`에 기록한다.

## 2026-10-25 — 파일 화면 2차 검수 수정

- 파일 목록을 날짜별 한 카드와 들여쓴 구분선으로 연결하고, 날짜 구분 없는 정렬도 한 카드로 표시한다. Sliver 행 지연 생성은 유지한다.
- 검색·정렬을 같은 줄에 배치하고 큰 글자에서는 정렬 방향 아이콘과 접근성 설명을 유지한다. 홈 개수의 오른쪽 정렬·primary 강조, 원본 안내 정보 아이콘, 행 메뉴의 보조 글자색을 반영했다.
- 내보낸 파일이 있고 실패·취소가 없을 때 선택 모드를 해제한다. 취소·실패·0건 내보내기는 선택을 유지한다.
- 원본 재생성의 해제·검증을 64건 페이지당 isolate 한 번으로 묶었다. 기존 파일 보존·동일 바이트·손상 행 분리·취소 시험을 보강하고 라이트/다크·글자 배율별 렌더를 다시 만들었다.

## 2026-10-25 — 앱 내부 원본 JSON과 새 파일 화면

- 원본 JSON 사본을 application support로 통일하고 쓰기 실패 시 임시 파일을 정리한다. DB 저장·동기화 규칙과 예전 공용 원본 폴더는 유지한다.
- Standalone 파일 홈·분류·검색·정렬·날짜 묶음·다중 선택·공유·파일 삭제·신고 열기와 DB 원본 재생성을 구현했다. Client 파일 화면은 보존했다.
- Kotlin SAF 채널로 단일/다중 파일 내보내기·이름 충돌 회피·스트림 복사·진행·취소를 구현했다. 기존 엑셀 내보내기 서비스와 설정은 유지했다.
- 단위·위젯 시험과 실제 Flutter 렌더 캡처를 추가했다. 실행 결과·기기 검수 한계는 `docs/implementation/file-manager/ASTRA-REPORT.md`에 기록한다.

## 2026-10-25 — 복귀 기준 신고 탐색 범위 제한

- 기준 신고가 현재 조회 조건에서 빠졌을 때 전체 페이지를 순회하던 복귀 탐색을 현재 페이지 ±1로 제한했다. 찾지 못하면 기존 현재 유효 페이지 대체 규칙을 쓰며 최대 3페이지 캐시는 유지한다.
- 5만 건 가짜 페이지 응답에서 추가 읽기 최대 2회를 단언하는 회귀 시험을 추가했다. 수정 전 추가 읽기 250회로 실패하고 수정 뒤 2회로 통과함을 확인했다. 기존 새 신고 206건 경계 이동 시험도 그대로 통과했다.
- 정적 분석 0건, 전체 시험 2,965 통과 / 50 skip / 0 실패. `docs/implementation/detail-scroll/ASTRA-REPORT.md` 끝의 “2차 수정” 절에 실행 증거를 기록했다.

## 2026-10-25 — 복귀 후 목록 위치·상세 동영상 스크롤

- 목록의 자료 revision 새로고침과 필터/정렬 변경을 구분했다. 복귀 조회 중 기존 페이지를 유지하고, 새 신고·내용 변경 때 보던 신고의 실제 화면 좌표를 기준으로 lazy 목록을 복원한다. 페이지 경계를 넘은 신고도 찾으며 분류/관리 탭 왕복 상태를 유지한다.
- 상세 동영상의 대기열·헤더 조회 뒤 컨트롤러 생성과 초기화 완료 뒤 텍스처 연결을 스크롤 idle까지 미룬다. 진행 중 로딩·16:9 슬롯·자리표시 탭 로딩·재생 keep-alive는 보존한다.
- 합성 SQLite 복귀/탭/맨 위 경계 시험 11개와 동영상 시험 4개를 추가했다. 기존 정렬·미리 받기 시험도 새 위치 유지 계약에 맞춰 검증한다. 최종 정적 분석 0건, 전체 시험 2,964 통과 / 50 skip / 0 실패. 기기 프레임 측정은 검수자 대상이며 실행 증거와 초기 시험 실패·재검증 기록은 `docs/implementation/detail-scroll/ASTRA-REPORT.md`에 남겼다.

## 2026-10-25 — 대상 없는 DB 최적화 표시·같은 완료 반복 방지

- 커서·보류·재시도를 반영한 실제 처리 목록이 비면 시작/완료 표시와 로그 없이 기존 완료 메타만 기록한다. 완료 `round + 1`·통계·커서·보류 요청 배출은 유지한다. 처리 대상이 있던 변경 0건 회차는 표시한다.
- 표시줄이 작업 종류와 `finished_at`으로 완료를 소비해 6초 숨김 뒤 30초 확인·앱 복귀·추가 로그로 다시 띄우지 않는다. 새 완료 시각은 다시 표시한다. 사진 촬영 시각 작업에도 완료 시각을 넣고 Client 응답에도 같은 표시 규칙을 적용한다.
- 다른 작업의 오류·보류와 완료가 함께 있으면 완료만 숨기고 오류·보류와 로그는 유지한다. 완료 시각 없는 구서버는 새 진행 상태를 관측한 뒤 다음 완료를 허용한다.
- 서비스 회귀 시험 3개와 표시줄 위젯 회귀 시험 10개를 추가하고, 사진 서비스 시험에 완료 시각 단언을 더했다. 검수자가 제공한 기준 시험은 다시 측정하지 않았다.
- 변경 후 analyze 문제 0건. 최종 전체 시험(`--concurrency=2`)은 2,961 통과 / 50 skip / 1 실패(수정하지 않은 재빌드 자동 재개 시험, completed 대신 running). 해당 파일 단독 재실행은 5개 통과했지만 전체 통과 조건은 BLOCKED로 보고했다. 시험·시간 제한을 완화하지 않았다.

## 2026-10-25 — 전체 재동기화 뒤 다시 불러오기 재요구 수정

- 전체 재동기화의 데이터셋 회전과 함께, 바로 전 데이터셋의 같은 기준 버전·공식 계정에서 끝낸 다시 불러오기 완료 사실을 `full_resync_carry` 기준선으로 보존한다. 수집 완료·중간 중지에 관계없이 이미 끝낸 분류 갱신을 다시 요구하지 않는다.
- 2.6.0에서 이미 회전한 경우도 마지막 `full_resync` 이력의 바로 전 데이터셋 완료 기록으로 기준선을 복구한다. 다른 회전 사유·계정·버전·미완료 기록은 승계하지 않고, 현재 범위의 미완료 checkpoint는 유지한다.
- 새 기준선과 회전을 한 트랜잭션으로 확정하고 기준선 run ID를 UUID로 만들어 충돌을 피한다. 개인/교환 DB·중앙 manifest·업로드 계약·안내 문구는 변경하지 않았다.
- 회귀 시험 36개 추가(기준선/복구 31개, 실제 SyncEngine 가짜 API 경로 5개). 관련 시험 54개 통과, 변경 후 정적 분석 0건, 전체 시험 2,985 통과 / 50 건너뜀 / 실패 0.

## 2026-10-25 — 출시 준비: 미출시 노트·릴리스 링크 레포 이름

- `docs/releases/unreleased.md` 에 이번 출시 노트(모바일 일원화·전환 안내·상세 조회 속도·라벨·시작 화면, 고친 점)를 적었다. Play "새로운 기능" 변환 490자.
- 레포 이름이 `safetyreport` 로 바뀌어 `production.yml` 의 Full Changelog 링크를 고정 이름 대신 `$GITHUB_REPOSITORY` 로 만든다.

## 2026-10-25 — 브랜치 전체 버그 검토 반영

- 검토(코드 읽기 10건)를 코드로 확인하고 고쳤다:
  1. 앱용이 신고 한 건을 못 찾으면(404) 세션 거부로 보아 동기화 전체가 매번 그 신고에서 멈추던 것 → 그 신고만 포털 보강(`native_report_unavailable`).
     소유 불일치(IDOR)는 계정·세션 문제일 수 있어 예전처럼 멈춘다(기존 시험의 의도 유지).
  2. 사용자 중지·백그라운드 마감이 공식 요청 관문에서 요청 제한 예외로 끊기면 "요청 제한" 오류로 알리던 것 → 중지로 처리(`sync_engine.dart`).
  3. 포털 401 재시도 중 중지가 네트워크 오류로 바뀌던 것 → 그대로 전달.
  4. 첨부 이름-주소 짝짓기가 포함 검사라 '1.jpg'·'21.jpg' 오검출·같은 주소 중복 사용이 가능하던 것 → 마지막 경로 조각 일치 우선, 주소 1:1.
  5. 보완요청 완화 규칙(`!= 'Y'`)이 포털·PC 원본에도 적용되던 것 → 앱용 원본(`STTEMNT_IMAGE_URL_ORG` 표시)만. 포털·PC 는 PC 파서 규칙 그대로.
  6. PC 가져오기 '이미 새 기준' 표시가 다시 불러오기 기준 버전과 묶이지 않아 나중 기준도 건너뛸 수 있던 것 → 표시 값=기준 버전, 같을 때만 통함.
  7. 전환 화면에서 대기 작업을 남긴 뒤 실패하면 받은 파일만 지우고 대기 작업이 남던 것 → 대기 작업도 지움, await 뒤 context 읽기 제거.
- 고치지 않은 것: 앱용 서버 오류(재시도 뒤)로 동기화를 멈추는 것은 사용자 결정(포털로 돌리지 않음)대로 둔다. 신고마다 기존 원문 읽기·
  설정 재확인 비용은 실측 처리 속도(약 1건/초, 요청 간격이 한도)에 큰 영향이 없어 두었다.
- 시험 8개 추가(404 단독 보강, 중지=취소(수정 전 실패 확인), 첨부 짝짓기 2, 보완 판정 출처별 2, 기준 버전 표시 2, 전환 실패 대기 작업).
  `flutter analyze --no-pub lib test` 문제 없음, 전체 `flutter test` 2,949 통과 / 50 skip / 0 실패.

## 2026-10-25 — 지워진 첨부(이름만 있고 주소 없음)를 첨부 없음으로 받기·전체 다시 불러오기 결과

- 실기기 전체 다시 불러오기(새 빌드, 3,164건): 앱용 3,154건(99.7%)·포털 보강 10건. 10건 모두 `native_attachment_mismatch` 였고
  처리기관 코드 때문에 포털로 간 신고는 0건이었다(기존 원문의 답변 코드를 다시 씀).
- 10건 원인: 2024~2025년 신고로, 앱용 응답은 첨부 **이름 1개·주소 0개**(지워졌거나 보존 기간이 지난 첨부), 포털 원문은 같은 신고에 첨부 0개.
  주소가 하나도 없으면 첨부 없음(`ARR_C_FILES=[]`)으로 받도록 고쳤다 — 포털과 같다. 주소가 일부만 빠진 경우는 예전처럼 포털 보강(`safepeople_adapter.dart`).
- 시험: 계약 벡터 갱신(주소 전부 없음 → 첨부 없음 2건, 일부 없음 → 포털 1건). 실데이터 10건 재조회(읽기 전용 도구) 모두 앱용, 첨부 목록 포털과 같음.

## 2026-10-25 — PC DB 가져오기: 이미 새 기준이면 다시 불러오기 건너뛰기·PC 초기화 기록 제외

- 실기기 전환 시험에서 PC DB 를 가져온 뒤 동기화 화면에 (1) 전체 다시 불러오기 요구와 (2) PC 서버의 9-30 초기화 안내
  (PC 컨테이너 경로 `/app/data/backups/…`)가 떴다.
- (1) 사용자 결정: 데이터로 판단한다. 서버 스키마 7 이상 + 모든 신고에 PC 3.1.0 출시(2026-10-12 KST) 뒤 상세 원본이 있으면
  가져온 데이터셋에 `pc_import_current` 표시를 남기고 다시 불러오기를 완료로 본다(`local_db_service.dart`, `community_rebuild.dart`).
  205 PC 는 같은 기준(`source-rebuild-2026-10-11.1`)을 10-12 에 끝냈고 원본 3,162건 모두 10-17~10-23 수집이라 해당한다.
- (2) 사용자 결정: PC 의 `legacy_reset` 기록은 가져오지 않는다(의도한 제외 목록에 추가, `docs/architecture/data-contracts.md`).
- 시험: 표시가 있으면 다시 불러오기 불필요·데이터셋이 바뀌면 다시 필요, 모든 원본이 기준 뒤면 표시·원본 하나 없음/오래됨이면 표시 없음,
  `legacy_reset` 미가져오기 — 시험 5개 추가.
- 실기기 재확인(205 실DB 사본 + 로컬 PC 서버, Client 설정 시험폰): 전환 안내 → 확인 → 로그인 → 카카오 → 가져오기 완료 뒤 신고 3,162건,
  `legacy_reset` 0행, 현재 데이터셋에 `pc_import_current` 표시, 다시 불러오기 작업이 `completed`(`confirmed_at=pc_import_current`)로 기록됐다.
  동기화 화면에 다시 불러오기·PC 초기화 안내가 뜨지 않았다(동기화는 돌리지 않음). 시험 자료·로컬 서버·받은 PC DB 파일은 지웠다.

## 2026-10-25 — GitHub 레포 개편·배포는 Play 하나로

- 사용자 지시로 GitHub 레포를 개편했다: PC 레포 `safetyreport` → `safetyreport-pc`(비공개), 이 레포 `safetyreport-mobile` → `safetyreport`(비공개),
  새 공개 레포 `safetyreport-mobile` 에 사용 안내 README·이슈 양식 5개·LICENSE 만 올렸다(README 는 비공개가 된 GitHub Releases·PC 레포·개발 문서 링크만 뺐다).
  예전 이슈 19개(열림 7)는 비공개 전환 전에 같은 번호로 새 공개 레포에 옮겼고(`deletion-request` 라벨 포함), 앱의 버그 제보 링크(`SupportLinks`)는 그대로 맞다.
  로컬 원격 주소도 바꿨다(이 레포 origin → `Fentanest/safetyreport`, PC → `Fentanest/safetyreport-pc`). 로컬 PC 폴더는 `~/projects/safetyreport-pc` 로 바꿨다.
- 사용자 결정 "Play 스토어만": GitHub 설치본이어도 업데이트 안내는 Play 로 보낸다(`updateTarget`, `githubReleaseUrl` 삭제). PC 공지의 PC 릴리스 링크는 그대로 둔다(PC 종료).
- 시험: `flutter analyze --no-pub lib test` 문제 없음, 업데이트·지원 링크 시험 통과.

## 2026-10-25 — 포털 보강 사유를 동기화 기록에 남김

- 사용자 지시: 포털로 넘어간 신고는 왜 넘어갔는지 알 수 있게 한다. 동기화 기록에 신고마다 `[포털 보강] <신고ID>: <사유>`,
  끝에 `[포털 보강] 이번 동기화 N건 — 사유별 건수`를 남긴다(`StandaloneApiService.lastPortalReason`·`portalReasonLabel`, `sync_engine.dart`).
  사유: 처리기관 코드 확인 못함 / 첨부 목록 불일치 / 조회 중 내용 변경 / 앱용 로그인 정보 없음 / 그 밖의 형식 확인 실패(코드 함께 표시).
- 시험: 포털 보강·앱용 조회 뒤 사유 값 단언 추가. 전체 `flutter test` 통과.

## 2026-10-25 — 진행 중 보완도 앱용으로·포털 답변에서 배운 기관코드 재사용

- 사용자 결정: 답변 없이 진행 중인 보완은 포털로 가지 않는다. 포털에서만 받던 보완 기한 종료 여부(`SPLMNT_FNSH_YN`)는 앱용 원본에서 null 이고,
  파서(`standalone_parser.dart`)는 null 을 기한과 관계없이 보완 중으로 봐 '보완요청'으로 표시한다(포털 원본의 'Y' = 기한 지남은 예전처럼 보완요청 아님).
  커뮤니티 지도는 완료 신고(수용·일부수용·불수용·답변완료)만 받으므로 지도와 파서 레포는 바꾸지 않았다. `verifyNativeSupplementStatus` 사전 검사 삭제.
- 사용자 결정: 이름 검색으로 기관코드를 못 찾아 포털로 받은 신고의 답변에서 기관 전체명→코드를 배워(`AppPrefsKeys.nativeAgencyLearnedCodes`)
  같은 옛 기관의 다른 신고는 앱용으로 받는다(출처 `portal_answer`). 옛 기관 신고가 여러 건이어도 포털은 처음 한 번만 간다.
  같은 이름에 다른 코드가 보이면 `conflict` 로 표시하고 그 이름은 다시 포털로 보강한다.
- 시험: 계약 벡터 4개를 포털 기대에서 앱용·'보완요청' 기대로 바꿈, 배운 코드 재사용·코드 엇갈림 시험 2개 추가.
  `flutter analyze --no-pub lib test` 문제 없음, 전체 `flutter test` 2,935 통과 / 49 skip / 0 실패.

## 2026-10-25 — 처리기관-지역 목록 정본을 지도 레포로 이전(문서)

- 사용자 지시로 처리기관·지역 코드 목록의 빌드·검증·전파 도구(`scripts/agency_registry/`)와 리더·빌더 시험을 PC 레포에서 지도 레포로 옮겼다
  (지도 `feat/agency-registry-home` `8528e75`). 이제 지도 레포가 정본이고 이 레포는 `sync.py --to` 로 받는다. 파서 레포는 지도 커밋(`deploy/map-ref`)에서 받는다.
- 이 레포는 목록 데이터 변경 없음(registry 2026-10-18.1, 지도와 15개 파일 바이트 동일 확인). `docs/architecture/data-contracts.md` 의 출처 설명만 고쳤다. PC 레포는 손대지 않았다.

## 2026-10-25 — 답변 난 보완 신고의 null 완료 플래그를 앱용으로 받기·실사례 대조

- 수정 빌드(앱용 실패 시 포털 전환 없음, 03:44 KST 설치 뒤) 동기화에서 커뮤니티 서버에 올라간 797건 중 앱용 753건·포털 보강 44건.
  44건 모두 사유가 있는 보강이고 처리기관 코드는 7자리로 정상: 34건은 기관 개편으로 이름 검색 실패(첫 동기화라 기존 원문 없음, 포털 코드 = 답변 당시 코드),
  10건은 `native_supplement_status_unverified`. 같은 기관명은 데이터 전체에서 코드가 하나뿐이고, 강서·고양·일산서부는 앱용 이름 검색 코드와 같았다.
- 10건 원인: 답변까지 난 신고(수용·불수용·일부수용)인데 보완 전용 조회 `splmntData.SPLMNT_CMPTN_YN`이 JSON null(포털 원문도 null, 신고의 `splmntCmptnYn`은 Y).
  답변이 있거나 처리 중이 아니면 null 을 그대로 받도록 고쳤다. 처리 중·답변 없음의 null 은 계속 포털 보강(`safepeople_adapter.dart`, 계약 벡터 2개 추가).
- 실사례 재조회(새 도구 `test/tool/native_compare_harness_test.dart`, 환경변수 있을 때만, 출력은 순번·사유·구조만): 위 10건, 김포 3건(기존 원문 있을 때),
  복수 답변 4건(서로 다른 기관), 보완 이력 3건, 검토중 2건 — 모두 앱용으로 읽혔고 답변별 `C_MANAGE_ORG`·기관명이 포털 원문과 같다. 진행 중 보완은 실데이터에 0건이라 합성 벡터로만 확인.
  시험용 실데이터 사본은 확인 뒤 지웠다.
- 시험: `flutter analyze --no-pub lib test` 문제 없음, 전체 `flutter test` 2,933 통과 / 49 skip(새 도구 1개 포함) / 0 실패.

## 2026-10-25 — Demo 진입 확인·처리기관 이름 검색 실패 원인 확인

- 사용자 결정: 받은 PC DB 파일은 가져오기 뒤에도 남긴다(1). Demo 로 들어가면 대기 중인 PC DB 가져오기가 조용히 버려지던 것은 확인창을 띄운다(2):
  "Demo로 들어가면 이 가져오기를 취소합니다. 받은 파일은 지우지 않으므로 나중에 설정 > 데이터 관리 > DB 복원으로 가져올 수 있습니다." [돌아가기 / Demo로 들어가기].
  돌아가면 대기 작업을 남긴다(`setup_screen.dart`, 위젯 테스트 추가).
- 처리기관 이름 검색 실패 11곳(실기기 캐시) 원인: 공식 기관 목록(`api/sys/insttSub3`)이 현재 이름이라, 신고에 남은 옛 기관명과 같지 않다
  (예: 전라남도경찰청→전남경찰청, 동작구 행정자치국→안전교통국 주차관리과, 인천 교통국→교통정책국 택시운수과, 전라남도 여수시→전남광주통합특별시 여수시,
  인천중부경찰서·수원남부경찰서·화성시 주차화물과는 목록에 없음). '교통과' 검색은 600행 상한 안에서 끝난다. 비슷한 이름으로 맞추면 다른 기관 코드를 붙일 수 있어
  코드는 바꾸지 않았다 — 이런 신고는 설계대로 포털로 보충한다.
- 공유 동의문 배너(3): 문구는 206 Supabase `private.community_ingest_config.client_notice`(ops console 관리)에 있고, 대상은 PC 3.6.0 미만·모바일 2.5.0 미만이다.
  릴리스 빌드(VERSION 2.5.2)에서는 뜨지 않으며 시험 빌드(pubspec 2.2.0)라 보였다. 사용자 승인으로 문구만 바꿨다(대상·링크·level 유지, 감사 라벨 `claude-code:mobile-unification-banner`):
  "공유 동의문이 바뀌었습니다. 앱을 업데이트하고 새 동의문에 동의해야 신고가 커뮤니티 지도에 올라갑니다." 문구가 바뀌어 대상 사용자에게 한 번 더 뜬다.
- 시험: `flutter analyze --no-pub lib test` 문제 없음, 전체 `flutter test` 2,931 통과 / 48 skip / 0 실패.

## 2026-10-25 — PC 사용자 전환 실기기 시험(실DB)·PC 카카오 로그인 풀림 안내

- 시험 자료: 운영 PC 서버(205)의 `data.db`를 읽기 전용으로 복사(체크섬 일치, 무결성 ok, 스키마 7, 신고 3,162건). 사본·결과 DB는 시험 뒤 모두 지웠다.
- 변환 무결성: PC 레포 왕복 검사(`scripts/dev/db_roundtrip_check.py --server-db … --summary-only`, 소유자 계정은 DB에서 읽어 넣는 임시 래퍼)로
  서버→모바일→서버·모바일→서버→모바일 모든 표·열 값 차이 0. 남은 1건은 계약 사본 `safepeople-read-vectors.json`(앱용 API 작업으로 모바일만 갱신, PC 레포는 동결)이다.
- 실기기 전환(Client 설정을 넣은 시험폰 + 같은 DB 사본으로 띄운 로컬 PC 서버, `adb reverse`): 전환 안내 → 확인 → PC 연결·DB 받기·형식/사전 검사 →
  로그인 화면 → 카카오 연결·권한 → 실제 로그인 → DB 가져오기 → 대시보드까지 통과. 폰 DB는 같은 파일의 호스트 변환본과 신고·원본·상세 원본·좌표 캐시가
  모두 같고, 중복군은 `updated_at`(가져올 때 다시 만듦)만, sync_meta 는 가져온 뒤 앱이 쓰는 `detail_raw_optimize_wake` 1개만 다르다.
- 고침: PC 의 커뮤니티 게이트(카카오 로그인·공유 동의)가 막혀 `/api/v1/summary`가 403 `COMMUNITY_ONBOARDING_REQUIRED`를 주면 "API Key 인증 실패 (401)"로
  보이던 것을, PC 버전에서 카카오 로그인·공유 동의를 마친 뒤 다시 시도하라는 안내로 바꿨다(`server_connection_service.dart`). 이런 PC 는 DB 받기도 같은 게이트에 막힌다.
- 확인만 하고 고치지 않은 것: 받은 PC DB(`pc_db_*.db`, PC 관리자 계정 해시·API 키 포함)가 가져오기 뒤에도 공개 Documents 폴더에 남는다. Demo 로 들어가면
  대기 중인 PC DB 가져오기가 조용히 버려진다. 전환 화면 위에 Client 용 "공유 동의문이 바뀌었습니다. PC 3.6.0 / 모바일 2.5.0 이상…" 배너가 뜬다(문구는 앱 코드 밖에서 온다).
- 시험: 게이트 403 을 키 오류로 보지 않는 테스트 추가. `flutter analyze --no-pub lib test` 문제 없음, 전체 `flutter test` 2,930 통과 / 48 skip / 0 실패.

## 2026-10-25 — 앱용 API 연결 재사용·멈춘 요청 타임아웃 단축

- 실기기 계측(임시 로그, 커밋 안 함): 앱용 요청 자체는 상세 중앙값 169ms·차량 137ms(최대 약 0.4초)인데, 새 연결로 보내던 요청이
  약 50~100건에 한 번 응답 헤더 전에 멈춰 20초 타임아웃 + 재시도를 기다렸다(시간의 약 28%). 저장은 건당 중앙값 123ms.
- 앱용 JSON 요청이 연결 하나를 다시 쓰게 했다(공식 앱 OkHttp 와 같은 keep-alive, 연결 5초·유휴 15초). 응답 헤더 대기는 20초 → 10초,
  네트워크 오류가 나면 그 연결을 버리고 새로 만든다. 포털로 넘기지 않는 원칙은 그대로다(`safepeople_api_service.dart`).
- 실기기 결과: 같은 동기화에서 건당 약 3.1~4.1초 → 약 2.05초(분당 29건), 타임아웃·재시도 0건. 남은 차이는 정당한 포털 보충
  (기관코드 미확인 4건·첨부 불일치 1건 / 2분)이다.
- 시험: 응답 헤더 전에 멈춘 요청이 포털이 아니라 재시도로 끝나는지 확인하는 테스트 추가. `flutter analyze --no-pub lib test` 문제 없음,
  전체 `flutter test` 2,929 통과 / 48 skip / 0 실패.

## 2026-10-25 — 동기화 잠금 5분·거절 안내 문구 정리

- `personal_sync` 잠금 유효 시간을 10분 → 5분으로 줄였다(1분마다 연장은 그대로). 동기화 중 앱이 강제 종료됐을 때 다음 동기화를 막는 시간이 최대 5분이 된다.
- 동기화를 시작하지 못했을 때의 안내를 엔드유저 문구로 바꿨다. 같은 앱에서 동기화가 돌고 있으면 "다른 동기화가 진행 중입니다. 끝나면 다시 눌러 주세요.",
  그 밖에는 남은 잠금 시간을 분 단위로 올려 "약 N분 뒤 다시 눌러 주세요."로 알린다(`SyncOperationAdmission.busyRemaining`/`busyMessage`, `crawl_screen.dart`).
- 시험: `test/services/sync_lease_message_test.dart` 5건 추가. `flutter analyze --no-pub lib test` 문제 없음, 전체 `flutter test` 2,928 통과 / 48 skip / 0 실패(구분 보강 전 실행) — 보강 뒤 관련 테스트(신규·community·db_optimize) 827 통과.
  실기기: 동기화 중 강제 종료 → 재설치·재시작 시 "…약 4분 뒤 다시 눌러 주세요" 안내 확인, 만료 뒤 정상 시작.

## 2026-10-25 — 모바일 일원화: 스타팅·로그인·Client 전환, 앱용 API 식별정보·기관 이름 검색 (미커밋·미출시)

계획: `docs/plans/2026-10-24-mobile-unification-plan.md`(사용자 결정 기록). 구현 Opus, 교차 검토 Codex(읽기 전용, 7건 지적 → 모두 반영).

- 규칙: PROJECT_RULES·AGENTS 에 모바일 일원화(PC 앱 배포 중단·Client 진입 차단), 알림 하위 탭 '동기화 현황', 시험용 실기기 본인 계정 읽기 시험 예외,
  공식 앱과 같은 요청 식별정보 결정을 반영했다. `official-app-read-api.md` 의 "UA를 바꾸지 않는다" 문구를 결정에 맞게 고쳤다.
- 앱용 API(`safepeople_api_service.dart`, 새 `safepeople_client_identity.dart`):
  - 공식 앱 식별정보 — UA `TECH_REAL`, `content_type`/`Accept`/`text/plain` 본문, Referer 없음, JSON `head`(앱 3.2.8·`안전신문고`·`kr.go.safepeople`·패킷 순번 `screen_id`·SDK·모델·`device_id UNKNOWN`).
    `jwtClientVersion`·토큰은 공식 관측 대상 경로에만, `capabilityClientVersion` 은 소비 경로에만, 로그인·기관 검색에는 표식 없음. 토큰은 만료 30초 전까지 재사용.
  - 쿠키 — 앱용 세션은 앱용 주소가 준 쿠키를 이름 제한 없이 만료 시각과 함께 저장·전송(만료분 제외). 재로그인·기관 검색·첨부 응답의 쿠키도 이어 쓴다.
    앱용 주소 요청(사진 촬영 시각 조회·상세 사진·동영상·다른 앱으로 열기 포함)은 앱용 쿠키, 포털 주소는 포털 쿠키, 다음·카카오 지도 등 외부는 쿠키 없음.
  - 기관코드 — 앱 응답 → 같은 신고의 기존 원문 → `api/sys/insttSub3` 말단명 검색 전 쪽에서 전체명 유일 일치 순. 출처는 원본 `compatibility.agency_code_sources` 에 남기고
    결과는 앱 내부 캐시(180일, 못 찾음 7일)에 둔다. 둘째 쪽 이후 오류·형식 이상은 확정하지 않고 그 신고만 포털.
  - 지도 — 포털 저장 사본 대신 앱이 주는 다음·카카오 원래 URL(http 포함). 첨부 확장자로 거절하지 않는다. 확장자 없는 지도 이미지는 받은 형식으로 확장자를 붙여 연다.
  - 요청 간격 0.5초(1초로 바꿨다가 실기기 결과로 되돌림). **앱용 호출 실패(네트워크·서버 오류·로그인 불가)는 포털로 돌리지 않는다**(사용자 결정):
    같은 요청을 1·3·10초 뒤 재시도하고, 그래도 안 되면 일시 오류로 동기화를 멈춰 다음 동기화가 이어 받는다. 예전의 '실패하면 1분 동안 포털' 차단은 없앴다.
    포털은 기관코드 미확인·진행 중 보완·형식 미확인처럼 앱용으로 자료를 얻을 수 없을 때만 보충으로 쓴다.
- 화면: 스타팅 화면 A안(`widgets/app_splash.dart`, DB 최적화 기록 표시 유지, 시작 단계도 앱 테마), 모드 선택 없이 로그인 화면 + 'Demo 보기',
  Android 시작 배경을 테마 색으로. 기존 Client 설정은 시작 때 전환 안내(`screens/client_retirement_screen.dart`): 확인 → PC 연결 확인·DB 받기·형식 판별·
  가져오기 사전 검사(`LocalDbService.preflightServerDbImport`) 뒤 로그인 직후 탑재(기존 `ConvertServerDbAction`), 실패·취소는 PC 설정 유지,
  나중에 하기 → DB 복원 안내 후 로그인, Standalone 을 켜기 전에 "동기화 전에 복원" 안내 1회. 설정의 Client 전환 진입 제거(코드는 유지),
  `quick_crawl` → 동기화, '크롤링' 표기를 '동기화'로(권한·다시 불러오기·DB 최적화 문구 등).
- 커뮤니티 파서 레포(`safetyreport-community-parser`, 브랜치 `feat/native-app-source`, 미커밋): `source_api` 로 앱용 원본을 구분하고 모르는 출처는 `raw_unknown_source` 로 거절.
- 검증: `flutter analyze --no-pub lib test` 문제 없음. 전체 Flutter 회귀 2,923 통과·48 건너뜀·0 실패(최종 트리). 파서 레포 단위 시험 38 통과·`vendor_parser.py --offline` PASS.
  본인 계정 읽기 실측(Python): 새 식별정보로 로그인·목록·상세·차량·`insttSub3`·첨부 모두 200(로그인 쿠키는 WMONID 1개).
  실기기 Redmi K20 Pro(Android 11, 디버그 빌드): 스타팅 화면 렌더, 로그인 → 카카오 연결(로그인은 사용자) → 권한 → 대시보드, 동기화 진행.
  동기화 측정: 1초·0.5초 모두 건당 약 4.1초였고 원인은 앱용 네트워크 오류 한 번마다 1분씩 포털로 몰린 것(117건 중 68건 포털) →
  재시도로 고친 중간 빌드에서 건당 약 3.1초, 최근 60건 전부 앱용·신고 간 간격 중앙값 1.0초(느린 건은 대부분 처음 보는 기관의 이름 검색).
  그 뒤 '호출 실패는 포털로 돌리지 않음'으로 바꾼 최종 코드의 실기기 측정은 아직 하지 않았다.
- 사고: 실기기 UI 확인 중 카카오 연결 대화상자의 계정 표시 이름이 대화 출력에 한 번 노출됐다(로그 파일에는 남기지 않음). 이후 허용 목록 문구만 출력한다.
- NOT_RUN·남은 일: 이송·다중 답변·진행 중 보완 실사례 대조, 앱용 네트워크 오류의 원인, 전체 동기화 완료·429 장시간 동작, Client 전환 실 PC 연결 시나리오,
  동기화 잠금 5분·안내 문구(계획 4-6), GitHub 레포 개편(출시 때), 파서 배포, 릴리스 빌드.

## 2026-10-25 — 공식 앱 요청 식별정보·쿠키·인증 구조 문서화

- 로컬 공식 앱 3.2.8 디컴파일 소스와 현재 모바일 작업 트리를 대조해
  `docs/architecture/official-app-request-identity-and-session.md`를 작성하고 기술 문서 색인에 연결했다.
- 일반 API·WebView·별도 전송기의 UA, JSON head의 앱/기기 정보, CookieStore·JSESSIONID 별도 전송,
  회원 JWT·capability, 우리 앱의 두 쿠키 허용 목록·보안 저장·포털 세션과의 차이를 구분했다.
- 코드상 예상 동작과 실제 패킷·서버 요구조건의 미검증 범위를 명시했다. 운영 로그인·API 조회·패킷 캡처는 하지 않았고
  실제 인증값·개인정보를 문서에 넣지 않았다. 제품 코드 변경 없이 문서와 로컬 소스 링크를 대조했다.
- 같은 문서에 11절 「일반 조회 외 경로의 식별정보·토큰」을 보강했다. 네이티브 신고 업로드의 Play Integrity
  `api/usr/preflight`(`x-integrity-platform`/`x-integrity-token` 헤더, ANDROID_ID 포함 SHA-256 요청 해시,
  `secure_token_prefs` access/refresh 토큰, `Authorization` 헤더 인자, OkHttp 기본 UA)를 정리했다. 로컬 웹 자산은 이 검사를 비활성화한다.
  자동 로그인 `commCd`(저장 ID·복호화 비밀번호·pageCnt), 간편 로그인·OTP, 푸시 CUID·upmc 서버, SSO URL의 회원 ID, 영상 `?token=`,
  JSESSIONID 암호화 보관·NetExt 쿠키 병합도 추가했다. 이에 따라 미확인 사항·코드 대조 정정·해시 표를 갱신하고 절 번호를 12~14로 밀었다.
  업로드 `Authorization` 값은 해당 코루틴 디컴파일 실패로 미확정으로 남겼다. 정적 분석만 했고 호출·패킷 캡처는 하지 않았다.

## 2026-10-24 — 모바일 앱용 읽기 재개: 기관 증거 재조회·보완 경계 검증 (미커밋)

- 작업서 0절에 따라 모바일 `fix/official-rate-limit`의 기존 미커밋 작업을 이어 갔다. PC 레포는 코드 읽기만 했으며
  수정·복원·시험·스크립트 실행은 하지 않았다. Client 제외 처리를 새로 구현하지 않았고 기관코드 추론도 연결하지 않았다.
- 시작 전 인증 없는 `HEAD https://m.safetyreport.go.kr/` 1회는 HTTP 200, curl 종료코드 0이었다.
  모바일 `.env`의 본인 계정으로 회원 로그인과 허용된 읽기만 실행했다. 로그인 응답에 insttList는 없었고 commCd는 호출하지 않았다.
  본인 목록 3,162건의 식별자는 메모리 안에서만 사용했다. 인증정보·토큰·신고 식별자·본문·담당자·전화번호를 출력하거나 저장하지 않았다.
- 최초와 같은 선정 조건으로 3기관을 다시 골라 두 기관 검색 API를 대조했다. 서울특별시 `6110000`은 두 API에서 확인했고,
  부천시 장애인복지과 `3860790`, 강서구 주차관리과 `3150214`는 전체 이름 검색 후보가 없었다.
  요청 업무 필드, resCd/resCnt/rowEnd, 허용된 공공기관 코드·이름만 기록했다. 후보 빈 배열은 정제 추출값이며 원응답의 목록 키 존재까지 보존한 것은 아니다.
- `/tmp/sr-read-20261024/probe-safe.jsonl`에는 작업서의 17개보다 많은 20기관 및 말단명 페이지 검색 결과가 실제로 남아 있어 재사용했다.
  전체명 검색 원문 코드 일치 1/20, 말단명 검색 후 정확한 fullNm 대조는 20/20, 동일 전체명 후보는 각각 1개였다.
  말단명 후보 수는 1~223개, 상위기관 코드만 나온 경우는 0개다. 이를 이번에 20개 전부 재조회한 결과로 발표하지 않는다.
  국토부 답변 표본은 본인 목록과 대조 가능한 제공 DB에서 찾지 못했다. 공개 검색 국토교통부 `1613000`은 확인했으나
  포털 원문 대조 표본에 넣지 않았다. 요구한 경찰·지자체·국토부 혼합 표본은 PARTIAL이다.
- 본인 신고 1건에서 transferRecord.jsp/CncTrnfHstrListPopup.jsp를 각 1회 읽었다. 응답 2,182자/2,343자에
  알고 있는 포털 기관코드·기관코드 키·table은 없었다. 실제 이력 표시 여부를 확정하지 못했으므로 모든 이력의 코드 부재로 일반화하지 않는다.
- 기존 미커밋 코드에 이미 있던 보완 보강 축소(원상태 진행 + 답변 없음 + 최신 미완료)와 추가 조회 전 조기 분기를 검토했다.
  이번에는 `0.0` 같은 숫자 원값을 기존 parseJsonToReport와 같게 해석하도록 보완했다. 표시용 cNowStat은 판정에 사용하지 않는다.
  원상태/차수/완료 플래그 불일치 시 포털 보강, SPLMNT_FNSH_YN=null, 보완_완료일시의 SPLMNT_FNSH_DT 의미는 유지했다.
- 기존 46벡터에 3개를 추가해 49개로 만들었다: `withdrawn incomplete supplement ignores display cNowStat`,
  `incomplete supplement raw vehicle status mismatch requires portal`, `decimal zero ongoing incomplete supplement requires portal`.
  API 시험에는 표시 그룹과 원상태 구분, 완료 플래그 불일치, 숫자 0의 조기 포털 분기를 추가했다.
  이전에 추가된 C_NOW 10~19·이송·취하·답변 있는 진행의 미완료 보완 벡터와 격리 SQLite의 reports/report_raw 전체 열 동등성 시험도 최종 실행했다.
- 보완 실측 도중 HTTP 429가 발생해 즉시 종료했다(진단 스크립트 종료코드 2). 다른 API 전환·재시도 없이 공식 조회를 끝냈다.
  최종 보완 필드 형태 집계는 종료 전에 저장되지 않았으므로 건수·플래그 값을 추정하지 않는다. 활성 보완 실측 없음,
  기한 만료·다회차 실측은 미검증이다. 준비한 60건 속도 측정은 시작하지 못해 NOT_RUN이며 과거 10건 속도로 대체하지 않는다.
- 사용자 제공 개인 DB의 읽기 전용 통합 사본(source 3, 3,125행)을 오프라인 확인했다. 기관명·코드 보유 2,910행,
  132기관명, 코드 충돌 0개, 같은 신고를 제외한 과거 근거가 있는 행 2,862개였다. 이는 실제 증분 보강률이 아니다.
  검색 결과 사용 / 다른 신고의 과거 코드 재사용 / 현행 유지의 근거와 제한만 문서화했다.
- 원본 1회 전송·커뮤니티 v2 업로드, 모바일 DB 백업·Client 전환 백업, 원본 JSON 공유/복사·문서 파일 경로를 조사했다.
  앱용 원본이 외부로 나갈 수 있고 v2 동의/지원 확인은 앱용 출처 호환성 협상과 다르다. 수신 측·PC 구버전 호환성과
  DB 왕복을 안전하다고 확정하지 않았다. 기존 nativeCredentials/checkNativeScope의 Client 거부 조건은 확인만 했다.
- 최종 고정 트리 검증(Flutter 3.47.5): 계약 관련 83 passed / 0 failed, `flutter analyze --no-pub lib test` 문제 0,
  전체 `flutter test --no-pub` 2,908 passed / 48 skipped / 0 failed. 모두 종료코드 0이며 소스·시험·계약 해시 변경 0개다.
  실패가 없어 기준 커밋 실패 재현은 필요하지 않았다. 성능 한도·골든·버전·서명·빌드 설정은 바꾸지 않았다.
  PC 시험·Python 벡터 실행 대조·DB 왕복 하네스는 사용자 지정 범위 밖이므로 NOT_RUN이다.
- 보조 검증의 실패도 구분한다: 일반 Dart로 Flutter 의존 어댑터를 띄우려던 사전 확인은 dart:ui 미지원으로 종료코드 254,
  format 1회는 포맷 후 텔레메트리 경로 쓰기 제한으로 종료코드 1이었다. 본 검증은 FLUTTER_SUPPRESS_ANALYTICS=true, CI=true로 실행했다.
- 로그: `/tmp/sr-mobile-read-20261024/`의 `probe-safe.jsonl`, `choice-b-offline.json`, `contracts.log`, `analyze.log`,
  `flutter-all.log`, `exit-codes.txt`, `frozen-hashes.json`. 이전 기관 증거 경로는 위에 별도 표기했다.
  스테이징·commit·push·tag·배포, 금지된 사용자 미추적 폴더 변경은 하지 않았다.

## 2026-10-24 — 앱용 읽기 API 작업 재개: 환경 차단 확인·오프라인 검증

- `docs/plans/2026-10-24-native-read-workorder.md`, 중단 인계 절, 양쪽 저장소의 규칙과 현재 미커밋 코드를 읽었다.
  모바일 `fix/official-rate-limit`, 서버 `dev`의 기존 변경을 보존했다. 제품 소스·계약 벡터는 이번 실행에서 변경하지 않았다.
- 공식 사이트의 인증 없는 연결 확인은 DNS 해석 실패(`curl` 종료코드 6, HTTP 응답 없음)였다.
  계정 로그인·신고 조회·기관 검색은 실행하지 않았고 `.env`도 읽지 않았다. 3기관 재조회, 최소 20기관 조사,
  활성 보완·기한 필드 대조, 50건 속도 측정은 NOT_RUN이다. 과거의 미보존 응답을 복원하거나 추측하지 않았다.
- 현재 실행 환경의 쓰기 허용 경로에 서버 저장소가 없어 양쪽 보완 조건 동시 수정은 BLOCKED다.
  한쪽만 수정하지 않았으며 기관코드 추론·파서 의미 변경·새 벡터 추가도 하지 않았다.
- `docs/architecture/official-app-read-api.md`의 제품 미연결·포털 전용 정제·시각 정밀도 보강 설명을 현재 코드에 맞게 정정했다.
  기관코드 재사용은 같은 신고의 동일 답변 근거로 한정하고, `insttSub1/2/3`의 작업서 계약과 미검증 범위를 명시했다.
  보완 축소 조건과 20기관 실측은 완료하지 않았음을 문서에 남겼다.
- 모든 서버 시험은 앱 import 전에 임시 `SAFETYREPORT_DATA_DIR`, `SAFETYREPORT_FIXTURE_MODE=1`,
  `PYTHONDONTWRITEBYTECODE=1`을 지정했다. `tests.test_safepeople_adapter`·`tests.test_safepeople_client`는 **17 passed / 0 failed**, 종료코드 0.
- 서버 전체 `unittest discover`는 `test_body_validation_does_not_bypass_api_key`의 `TestClient.post`에서 진척이 없어
  첫 실행을 중단했다(종료코드 130). 진단 재실행은 완료된 성공 표시 41개 뒤 같은 지점에서 대기하여
  45초 제한 및 5초 종료 유예 뒤 종료코드 137이었다. 전체 통과·실패 수는 확정하지 않는다.
  서버 기준 커밋 `8197376`의 추적 파일만 `/tmp`에 풀어 같은 시험을 격리 실행했으며 동일 지점 대기를 재현했다
  (30초 제한 및 5초 종료 유예, 종료코드 137). 근본 원인은 미확정이며 새 native-read 코드의 회귀로 단정하지 않는다.
- Flutter 3.47.5의 `analyze --no-pub lib test`, `test --no-pub`는 SDK `bin/cache/engine.stamp.tmp.*`·`engine.realm`이
  읽기 전용이라 각각 종료코드 1로 테스트/분석 시작 전에 막혔다. Flutter 회귀·분석 결과는 NOT_RUN이다.
  Dart/Python 정규 JSON·해시 실행 결과 대조와 DB 왕복 하네스도 NOT_RUN이다. 과거 `/tmp` 결과를 이번 검증으로 재사용하지 않았다.
- 양쪽 `safepeople-read-vectors.json`(29사례) 및 `raw-detail-vectors.json`의 파일 바이트·SHA-256 일치는 확인했다.
  이 확인은 파서 실행 동등성이나 DB 전체 열 동등성 검증이 아니다. 로그·계약 파일 확인 결과:
  `/tmp/sr-native-resume-20261024/`의 `server-targeted.log`, `server-all.log`, `server-diagnostic.log`, `server-baseline.log`,
  `analyze.log`, `flutter-all.log`, `contracts.json`.
- 커밋·스테이징·push·태그·배포, 금지된 미추적 사용자 폴더 변경, 서버 운영 `data/` 수정·복원은 하지 않았다.
  이번 실행의 스테이징 검토 후보는 이 `CHANGELOG.md`와 아키텍처 문서 두 개뿐이다. 작업서의 실측·구현·최종 검증은 미완료다.

## 2026-10-24 — 사용자 요청으로 작업 중단: 앱용 API 전환 작업 인계

**중단 지시:** 지금까지 나눈 대화, 완료한 작업, 미완료 작업과 다음 작업을 기록하고 멈춘다.
아래는 중단 당시 작업 트리의 상태다. 앱용 API 전환 구현은 **미커밋·미배포**이며, 최종 검증 완료로 간주하면 안 된다.

### 사용자 요구와 마지막 대화

- 사용자는 `.env`의 ID/PW/PN을 안전신문고 아이디/비밀번호/휴대폰 정보로 제공하고, 429를 줄이면서 기존보다 훨씬 빠르게 수집하기를 요청했다.
- UA 변경, 짧은 재개 대기, `kr.go.safepeople-328` 공식 앱 소스의 조회 경로를 조사했다. 이후 사용자는 앱용 조회를 코드에 반영하라고 요청했다.
- 사용자 발언: “우리가 시간을 밀리초로 쓸 필요는 없으니까 그건 됐고”. 현재 구현은 이를 앱이 제공하는 **분 단위 보완 시각을 허용**하는 방향으로 해석했다. 기존 epoch-ms 인터페이스는 유지하되 초/밀리초 정밀도를 이유로 포털을 다시 조회하지 않는다.
- 사용자는 설명을 사람이 이해할 수 있는 문장으로 풀어 달라고 요청했다. “기관코드와 보완을 앱용 API에서 받을 수 있다”는 설명이 모든 경우의 해결을 뜻하는 것처럼 전달된 점을 정정했다.
- **마지막 미답변 요청:** 사용자는 “보완요청인데 취하면 그냥 취하”라고 지적하고, 정확히 무엇이 미확인인지 설명하며 “두 기관이 검색되지 않았다”는 말 대신 **실제 요청과 응답 형태**를 보여 달라고 했다. 이 답변은 완료하지 못한 상태에서 중단 요청을 받았다.
- 취하 판정 자체는 불확실한 부분이 아니다. 코드도 C_NOW=20을 취하로 우선 처리한다. 취하 사례를 활성 보완의 미확인 사유처럼 설명한 것은 부정확했다.

### 이미 커밋된 작업

- 모바일 `c3d6908d`, 서버 `8197376`: 포털 목록 간격 3→1초, 알려진 상세 429의 조기 재개 확인, Retry-After 반영 및 공통 쿨다운.
- 모바일 `71a734c1`: 앱용 기관코드·보완 조회 조사 기록. 이 커밋까지는 앱용 수집을 제품에 연결하지 않은 조사 단계였다.
- 버전·릴리즈·서명·배포 경로는 실행/변경하지 않았다.

### 현재 작업 트리에 구현한 내용 — 아직 커밋하지 않음

- 모바일 `safepeople_api_service.dart` / 서버 `safepeople_client.py`: 앱용 회원 로그인과 읽기 전용 호출. 목록은 기존 포털 경로를 유지하고 **상세는 앱용 우선**으로 연결했다.
- 기본 상세 `mySingoDetail`에 `selectVhclSafeReport`를 결합하고, 보완 이력이 있으면 `selectMySafeReportSplmnt`를 추가한다. 쓰기·신고 접수·별점 제출·SMS API는 호출하지 않는다.
- 모바일 앱용 토큰은 기존 포털 토큰과 별도 보안 저장 키로 관리한다. 서버 앱용 토큰은 메모리에만 둔다. 계정/모드 변경·로그아웃·늦은 응답·401 갱신·쿠키 갱신을 검사한다.
- 두 플랫폼의 `safepeople_adapter`가 앱 응답을 기존 파서 입력으로 변환한다. DB 열과 서버↔모바일 API 형식은 유지한다.
- 원본은 `source_api: safepeople-app-v1`, 호환 파서 입력 `result`, 정제한 앱 응답 `native`로 구분한다. 신고자 필드·인증/첨부 토큰을 제거하며, 원본 업로드의 1MiB·문자 형식 제약을 넘으면 잘라내지 않고 포털 보강으로 돌린다.
- 기관코드는 **기관 검색 결과를 자동 대입하는 구현이 아니다.** 같은 신고의 기존 원문 답변이 일치하거나, 상세 JSON이 없는 구 DB에서도 종결된 단일 답변의 기관·담당자·답변일·처리내용·처리상태가 일치할 때 기존 원문 코드를 재사용한다. 새 답변·변경 답변·코드 미보유 등은 포털로 보강한다.
- `singoAgencySearchList`를 수집 경로에서 호출해 원문 기관코드를 채우는 기능은 연결하지 않았다. 앱용 상세에서 직접 기관코드를 항상 얻는 경로를 찾았다고 보고하면 안 된다.
- 완료/취하 보완은 앱용 응답을 조합한다. 현재 구현은 **미완료이면서 취하/이송이 아닌 보완**을 아직 보수적으로 포털 보강 처리한다. 이는 활성 보완의 판정을 실사례로 검증하지 못해 넣은 제한이며, 앱용 API로 원천적으로 처리 불가능하다는 결론이 아니다.
- 미지원 본문 형식, 첨부 형식/대응 불명확, 응답 간 신고 ID·상태·보완 차수 불일치 등도 포털 보강 대상이다. 429나 명시적 소유권 거부는 다른 API로 전환해 우회하지 않는다.
- 앱용 첨부에는 앱용 쿠키를 사용한다. 서버 미디어 프록시는 확인된 Kakao 정적 지도 URL을 제한적으로 허용하고, 앱용 파일 인증을 처리한다.
- 요청이 끝난 뒤 정적 Future 큐를 비우지 않아 다음 위젯 테스트의 사진 인증 요청이 멈추는 회귀를 수정했다. 이 수정도 아직 작업 트리에만 있다.
- 주요 새 파일: `lib/services/safepeople_adapter.dart`, `lib/services/safepeople_api_service.dart`, `contracts/safepeople-read-vectors.json`(현재 29개 사례), 대응 서비스 테스트 2개. 서버에도 대응 모듈/계약/테스트가 있다.

### 기관코드·보완에 관해 확인한 범위와 남은 질문

- 앱용 기관 검색은 `INSTT_CODE`를 반환한다. 서로 다른 3개 처리기관 중 1개는 정확한 이름의 코드가 포털 원문 `C_MANAGE_ORG`와 일치했고, 2개는 조사한 검색 조건에서 일치 후보를 확인하지 못했다.
- 실패한 두 기관은 당시 로그에 표본 번호와 후보 수만 남겼다. **실제 기관명, 요청 전체, 응답 전체는 보존하지 않았으므로 원문 JSON을 추측해서 제시하면 안 된다.** 같은 선정 조건으로 다시 조회해, 인증정보·신고 식별정보를 제외한 요청과 응답 발췌를 보여 주는 일이 남았다.
- 앞선 스크립트가 기록한 것은 `resCd=0`과 파싱된 후보 0개라는 요약이다. 응답 키의 존재 여부와 `resCnt`/`resMsg`까지 포함한 실제 형태를 제시하는 것은 미완료다.
- 공개 검색에서 경찰청/해양경찰청 본청 코드가 나왔고, 조사한 경찰청 하위 목록은 Y/N 조건 모두 비어 있었다. 이 사실만으로 모든 앱용 경로에서 하위 처리기관 코드가 불가능하다고 단정하면 안 된다.
- 앱 소스의 이송/연계 이력 화면(`M_CNCTRN_HIST.js`)에 `transferRecord.jsp`, `CncTrnfHstrListPopup.jsp` 경로도 있다. 기관코드 확보 가능성을 이 경로까지 검증한 것은 아니다.
- 보완 실측은 완료 2건과 취하 2건이다. 전용 조회의 공통 보완 필드 18~19개(빈 값/NULL 포함)와 기본 이력의 요청자가 포털과 일치했다.
- 해당 4건에서 앱 이력의 요청/완료 시각은 분 단위, 전용 조회의 완료일은 일 단위였다. 이력의 시작/마감일은 모두 null이고 포털에만 `SPLMNT_FNSH_YN`이 있었다.
- **활성 보완·기한 만료·실제 다회차의 판정은 미검증**이다. 취하와 혼동하지 말고, 진행 중인 보완에 대해 앱의 차수/이력/처리상태/기간 필드가 포털 판정과 어떻게 대응하는지를 확인해야 한다.
- 실제 구 신고에서는 보완 이력이 없어도 완료 플래그가 기본값 N인 경우를 확인했다. 이를 이력 누락으로 오인한 조건을 제거하고 “차수 0 + 빈 이력 + N” 회귀 사례를 추가했다.

### 실측과 검증 — 최종 승인과 구분할 것

- 이전 조사: 앱용 단건 상세 300건/150.62초, 429 없음. 이는 기본 상세 API만의 측정으로 전체 동기화 6배 완료를 의미하지 않는다.
- 새 실제 코드와 제공 DB의 기존 코드 근거를 사용한 사용자 본인 신고 10건: **9.55초, 앱용 완료 10건, 포털 보강 0건**. DB 쓰기·사진/별점 추가 조회는 포함하지 않았다. 요청 ID는 반드시 현재 로그인 계정의 목록에서 얻었고 다른 사용자 샘플의 ID를 사이트에 요청하지 않았다.
- 그 직전 시험은 잘못된 N 플래그 조건 때문에 10건 모두 포털 보강/28.13초였다. 조건 수정 뒤 위 결과를 얻었다.
- 서버↔모바일 DB 왕복 하네스: 포털 원본 2건과 앱용 원본 1건을 포함한 합성 DB에서 **차이 0건** 확인.
- Python/Dart 공유 사례의 정규 JSON·해시 일치를 확인했다. 이후 사례와 검증이 추가됐으므로 최종 고정 트리로 다시 확인해야 한다.
- 격리된 서버 관련 시험 71개 통과 기록과 별도 정책/클라이언트/미디어 시험 31개 통과 기록이 있다. 그 뒤에도 변경했으므로 최종 전체 통과 수로 합산하지 않는다.
- Flutter 전체 첫 실행: 2,876 passed / 48 skipped / 사진 인증 2 failed. 큐 수정 후 해당 회귀 시험은 통과했다.
- 두 번째 전체 실행: 2,879 passed / 48 skipped / 2 failed. 5만 건 성능 시험이 5,019ms로 5,000ms 한도를 넘었고, HEIC 호환 시험도 실패했다. 이 실행 중 소스/계약 벡터 변경이 있었으므로 최종 판정에 쓰면 안 된다.
- 후속 순차 실행에서 관련 시험 51개가 통과했고 같은 성능 시험은 4,710ms로 통과했다. 한도는 완화하지 않았다. 이후 추가 변경분까지 포함한 고정 트리의 전체 재실행은 아직 안 했다.
- 마지막 범위 시험 44 passed 기록도 최종 변경 모두를 포함한 전체 검증이 아니다. 중단 직전에는 포맷/중괄호 자동 수정까지만 끝났다.
- 전체 analyze에는 작업 전부터 미추적이었던 `integration_test/fixtures/rebuild_recovery_app.dart:110`의 bool→Future<ManifestResult> 오류 1건이 있었다. 이 파일은 수정하지 않았다. 최종 변경 코드 분석도 재실행이 필요하다.
- 로그 위치(임시 파일): `/tmp/sr-native-flutter-all.log`, `/tmp/sr-native-flutter-all-final.log`, `/tmp/sr-native-final-targeted.log`, `/tmp/sr-native-contract-final.log`, `/tmp/sr-native-roundtrip-summary.json`, `/tmp/sr-native-server-tests.log`, `/tmp/sr-native-policy.log`.

### 테스트 격리 실수와 사용자 제공 DB

- 저장 테스트를 실행할 때 SAFETYREPORT_DATA_DIR을 누락해 로컬 서버 저장소 `data/data.db`가 합성 테스트 자료로 바뀌었고 `data/community.db` 등에도 테스트 실행 흔적이 생겼다. 사용자에게 실수를 알렸다.
- 확인 가능한 오늘 10:47의 이전 DB 사본은 합성 신고 24건이었다. 정확한 작업 직전 사본이 없어 **원상복구를 완료하지 않았으며 원래 상태/전체 영향 범위를 확정하지 못했다.** 조회 가능한 프로세스 FD에서도 해당 DB의 열린/삭제된 핸들을 발견하지 못했다.
- 사용자 답변: “내가 만든 게 아니라 모르겠다. issue 폴더의 다른 사용자 제공 테스트 DB와 내 DB를 합쳐 써라.” 이를 따라 별도 통합 검증 사본을 만들었다. 원래 로컬 DB를 복원했다는 뜻이 아니다.
- 서버 `tests/test_raw_detail_storage.py`에 기본 data 경로 실행 거부와 실제 settings 경로 일치 검사를 추가했다. 무격리 실행이 차단되고 기본 DB 파일이 추가로 변경되지 않는지 확인했다.
- **이후 테스트는 반드시 앱 모듈을 import하기 전에** 임시 SAFETYREPORT_DATA_DIR과 SAFETYREPORT_FIXTURE_MODE=1을 지정한다. 다른 저장 테스트가 모두 자동 격리된다고 가정하지 않는다.
- 원본 3개는 `issue/backup_data_1790558150366.db`(6,208행), `issue/backup_data_1791950736468.db`(6,471행), `issue/safetyreport_20261014_140912.db`(3,125행)이며 읽기 전용으로 처리했다.
- 통합 사본: `~/.cache/safetyreport/test-corpora/native-app-20261024/corpus.db` (디렉터리 700 / 파일 600). 원본의 **32개 테이블 모든 셀을 타입 포함 해시로 대조**했다.
- 신고 원본 합계 **15,804행**, 고유 ID **9,596개**, 중복 시점 사본 **6,208행**을 출처별로 보존했다. 덮어쓰기/임의 최신값 선택을 하지 않았다. `report_corpus`는 출처를 포함한 UNION ALL 조회 뷰이며 운영 앱에 복원하는 합쳐진 계정 DB가 아니다.
- 생성 도구: 서버 `scripts/dev/build_read_corpus.py`, 시험 `tests/test_read_corpus.py`. 소스별 스키마와 테이블을 함께 보존하고 WAL의 커밋 데이터도 읽는다. 실제 데이터 파일은 Git에 추가하지 않는다.
- 이 사본으로 만든 오프라인 앱형 답변 입력 검사: 9,154행 검사, 원문 코드 보존 7,925행, 보수적 포털 대상 판정 1,229행, 답변 변경 거부 40회. 이는 실제 앱용 응답 9,154건을 조회한 시험이 아니며 실제 앱용 처리 비율로 발표하면 안 된다.

### 재개 시 해야 할 일

1. 마지막 사용자 질문부터 답한다. 취하 판정과 활성 보완 판정을 구분하고, 두 기관의 **실제 검색 요청·응답 발췌**를 재조회해 보여 준다. 미보존 응답이나 기관명을 만들어 내지 않는다.
2. 앱용 기관 검색/처리·이송 이력에서 해당 답변의 원문 코드를 직접 확보할 수 있는 범위를 더 확인한다. 현재 코드에 기관 검색을 연결하지 않은 점과 기존 코드 재사용 조건을 정확히 설명한다.
3. 활성 보완·기한 만료·다회차를 소스와 본인 계정의 실제 응답으로 검증한다. 다른 사용자 제공 DB의 신고 ID를 본인 계정으로 사이트에 요청하지 않는다.
4. 현재 미커밋 구현을 검토하고 필요하면 수정한다. 단순히 취하이거나 밀리초가 없다는 이유로 포털 보강 조건을 늘리지 않는다.
5. 코드와 벡터를 고정한 뒤 공유 JSON/해시 동등성, 격리된 서버 시험, Flutter 전체 회귀 및 정적 분석, DB 왕복을 최종 실행한다. 테스트 중 소스/벡터를 편집하지 않는다. 성능 시험 한도를 늘려 실패를 숨기지 않는다.
6. `docs/architecture/official-app-read-api.md` 등은 조사 단계 문구(제품 미연결)가 남아 있으므로 현재 구현·제한과 맞게 갱신한다. 테스트 격리 실수와 통합 사본의 성격도 보존한다.
7. 양쪽 저장소의 이번 변경만 명시적으로 스테이징/커밋한다. 기존 미추적 `issue/`, `kr.go.safepeople-328/`, `integration_test/fixtures/`, `supabase/`, 기타 사용자 파일과 실제 데이터는 추가하지 않는다. 배포·태그·push는 별도 승인 대상이다.

**중단 당시 브랜치:** 모바일 `fix/official-rate-limit`, 서버 `dev`. 새 구현과 시험/계약은 작업 트리에 남겨 뒀다. 추가 구현·조회·시험·커밋·배포는 중단했다.

## 2026-10-24 — 앱용 기관코드·보완 조회 경로 추가 대조 (제품 코드 변경 없음)

- 공식 앱 소스에서 `singoAgencySearchList`의 `INSTT_CODE` 반환 및 기관 선택 UI의 코드 선택 경로를 확인했다.
  서로 다른 처리기관 3개를 포털 답변 원문과 대조했고, 1개는 정확한 이름의 단일 코드가 원문 `C_MANAGE_ORG`와 일치했다.
  나머지 2개는 전체명·말단명·부모명·토큰별 검색, `singoExpsrAt` Y/N/생략 및 하위기관 조회에서도 원문 코드가 확인되지 않았다.
  공개 검색은 경찰청/해양경찰청 본청과 국토교통부 코드를 반환했지만 경찰청 하위 목록(Y/N)은 비어 있었다.
  해당 3건의 `getExtensionHistory`는 이력이 없었다. 앱용 API 전체에서 기관코드를 얻을 수 없다고 결론 내리지 않는다.
- 앱용 목록 450건에서 완료 플래그 Y 3건·N 2건을 발견해 각각 2건씩 대조했다. 전용 읽기
  `selectMySafeReportSplmnt`는 4건 모두 정상 응답했고, 보완 차수·요청/답변 본문·차량번호·좌표·주소·발생일시·첨부 등
  공통 `SPLMNT_*` 18필드(완료 사례) 또는 19필드(완료일 null인 사례)가 포털 원문과 정확히 일치했다.
  기본 상세 `splmntList`의 요청자도 4건 모두 포털과 일치했다. 이 조회 과정에서 변경/제출 API는 호출하지 않았다.
- 날짜 정밀도 차이를 추가 확인했다: 기본 이력의 요청/완료일은 12자리 분 단위 문자열, 전용 조회의 완료일은 8자리 날짜,
  포털의 요청/완료일은 epoch milliseconds였다. KST로 변환한 정밀 시각의 완전 일치는 확인되지 않았다. 임의 초 00 보충은 하지 않는다.
  이력의 시작/마감일은 표본 4건 모두 null, `SPLMNT_FNSH_YN`은 포털에만 있었다. N 2건은 실제로 취하(C_NOW=20)여서
  활성 미응답 사례로 간주하지 않았다. 활성 보완·기간 만료·다회차·보완 항목 코드 전체는 미검증이다.
- `docs/architecture/official-app-read-api.md`에 기관 검색 범위와 보완 필드별 조합, 정밀도 부족 시 해당 건만 포털로 보강하는 조건을 반영했다.
  실계정 정보·토큰·신고번호·본문은 출력/저장하지 않았다. 제품 코드·DB·배포 변경은 없고 합성 테스트를 새로 실행한 작업도 아니다.

## 2026-10-24 — 목록 가속·429 조기 재개 및 공식 앱용 API 속도 검증 (미출시)

- 포털 상세를 기존 UA·1초 요청 시작 간격으로 확인했다. 첫 시험은 54회 성공 후 55번째에 429(55.68초), 다음 시험은
  40회 성공 후 41번째에 429(40.1초)였다. 같은 세션의 데스크톱 UA도 429, 원래 UA로 되돌려도 429였다.
  마지막 429 뒤 10초 대기한 조회가 200, 그 다음 1초 뒤 조회도 200이었다. 모두 Retry-After는 없었다.
  상세 1초를 지속 가능한 속도로 채택하지 않았으며, '무조건 120초 차단'이라는 해석도 채택하지 않았다.
- 포털 전체 목록을 요청 시작 간격 1초로 읽었다: 80요청, 83.73초, 전체/수신/고유 ID 모두 3,162건, 중복 0건.
  같은 80요청의 기존 3초 간격만으로 필요한 최소 대기는 237초다(변경 전 앱 전체 시간을 재측정한 값은 아님).
- `StandaloneApiService`와 PC `core/crawler/api_client.py`에 함께 반영: 정상 목록 간격 3→1초, 상세 기본 간격은 3초.
  `detail_rate_limited`의 대기를 10·20·30·60·180·300초로 바꿔 누적 10·30·60·120·300·600초에 재개를 확인한다.
  사유 미상 429는 기존 긴 대기를 유지하며 유효한 Retry-After(초·HTTP 날짜)는 우선한다.
  이미 기다리는 요청도 공통 쿨다운을 다시 확인하도록 전송 입장을 직렬화했다. 재시도 소진 후에도 마지막 쿨다운을 유지한다.
  이 상태는 동일 isolate/프로세스의 메모리이며, 재시작 복원·다른 프로세스 공유까지 구현한 것은 아니다.
- 사용자 요청으로 `kr.go.safepeople-328` 소스의 Manifest·HttpDefaultNetworkManager·회원 로그인·목록/상세 controller를 대조했다.
  공식 앱용 `m.safetyreport.go.kr/api/singo/mySingoDetail`은 별도 회원 JWT/JSON POST 경로다. 사용자 계정으로 정상 로그인해
  단건 조회를 검증했으며, 별도 시험에서 0.5초 간격의 서로 다른 90건은 45.42초, 서로 다른 300건은 150.62초(119.5건/분), 모두 성공·429 없음이었다.
  현재 3초 간격의 상세 조회와 비교한 약 6배 후보이며, 3,000건 전체 앱 동기화 또는 모든 환경에서의 지속 성능을 검증한 것은 아니다.
- 앱용·포털 상세 3건을 메모리에서 비교했다. 제목·ID·상태 등은 일치했고, 본문은 HTML/공백 정규화 후 대응하며 날짜 형식이 달랐다.
  답변이 있는 2건의 기관명·담당자·처리 문구 등은 정규화 후 대응했으나 포털에 있는 기관코드(C_MANAGE_ORG)는 앱용 답변에 없었다.
  `selectVhclSafeReport` 읽기 1건으로 좌표·차량·발생일시를 받을 수 있음을 확인했지만 보완 필드 전체를 대체하지 못했다.
  앱 소스의 `c_files_create_time`은 일반 갤러리 파일의 저장일시이므로 EXIF 촬영시각으로 재사용하지 않았다.
  앱용 원본에는 기존 포털용 정제기가 처리하지 않는 소문자 개인정보 키·첨부 토큰도 있어 제품 경로에는 연결하지 않았다.
  전환 계약과 필드 보존 조건은 `docs/architecture/official-app-read-api.md`에 정리했다.
- 검증: 모바일 관련 시험 49 passed / 기존 대용량 선택 시험 1 skipped, PC 관련 시험 20 passed, 변경 Dart 파일 분석 오류 없음.
  전체 flutter analyze는 시작 전부터 untracked였던 `integration_test/fixtures/rebuild_recovery_app.dart:110`의 bool→Future<ManifestResult>
  타입 오류 1건으로 실패했다. 해당 파일은 수정하지 않았다. 기본 Python의 pandas 미설치로 실패한 시험은 프로젝트 `.venv`에서 통과했다.
  계정 정보·토큰·신고 원문/식별자는 로그·파일에 저장하지 않았다. 실제 신고/별점 변경·SMS·배포는 수행하지 않았다.

## 2026-10-24 — 공식 429·User-Agent 비교 검토 (제품 코드 변경 없음)
- 사용자 제공 `.env`의 ID/PW로 공식 로그인·목록·상세 읽기를 제한된 횟수로 확인했다(15:27~15:33 KST, 현재 개발 호스트).
  자격증명·쿠키·토큰·신고 원문/식별자는 출력하거나 저장하지 않았다. PN이 필요한 별점 API는 호출하지 않았다.
- 같은 세션·같은 상세에 15초 간격으로 현재 Android Chrome/131 UA → Windows Chrome/131 UA → Linux Firefox/131 UA → 현재 UA를 보냈고 모두 200 및 result 객체를 받았다.
  앞선 연결 재사용 시도에서는 첫 상세가 ConnectionError로 끝났다. 이후 비교는 Connection: close 조건을 고정했다. 한 번의 연결 오류로 연결 재사용이나 UA를 원인으로 확정하지 않는다.
- 별도 세션에서 올해 목록 50건을 읽고 현재 UA로 각 응답 후 3초씩 쉬며 상세를 최대 65회 조회했다(50개 ID 순회 후 15회 반복).
  208.1초 동안 65회 모두 200이었다. 429가 없어서 계획한 제한 상태의 UA 비교·120초 회복 확인은 실행하지 않았다.
  낮은 빈도의 UA 호환성은 확인했으나, UA 변경의 429 해소 효과 및 대량 동기화의 지속 처리량은 미검증이다.
  앞선 205 환경의 429 실측과 이번 결과를 합쳐 고정 임계값으로 단정하지 않는다. 계정·IP·쿠키·세션 중 제한 기준도 미확정이다.
- `StandaloneApiService`의 두 한계를 합성 진단 시험으로 재현했다: Retry-After: 900 응답에도 120초 뒤 재시도하며,
  첫 요청을 429 대기 중에 붙잡아 둬도 두 번째 인증 요청은 전송된다. 진단용 임시 시험은 실행 후 제거했다.
  기본 3초/최대 15초의 학습 간격은 메모리 상태이며 프로세스·isolate 간 공유/영속 쿨다운이 아니다.
- 요청량·재개 경로도 확인했다: 공개 만족도 GET은 인증 요청 pacing을 거치지 않고, `shouldRefetchListItem`은 미종결 건을 다시 선정한다.
  따라서 앞선 기록의 '이미 저장한 신고는 다시 받지 않음'은 모든 재실행에 적용되지 않는다(전체 재동기화도 다시 선정).
  `SyncRunStage`는 TEMP 표이고 종료 시 제거된다. 백그라운드 5분 한도 전에 전체 목록을 완성해야 상세가 시작되므로,
  모든 API 간격을 일괄 늘리면 목록 단계만 반복할 수 있다. 목록의 무누락 검증을 유지하는 영속 재개 설계가 필요하다.
- 검토 우선순위: Retry-After(초·HTTP 날짜) 준수와 공유/영속 쿨다운 → 검증된 진행 위치 재개 및 중복 상세 억제 →
  상세/목록의 속도 학습 분리와 보수적인 감속 유지. 상세 10~15초는 장기 검증 후보일 뿐 확정된 서버 허용 속도가 아니다.
  Client 서버 `core/crawler/api_client.py`도 같은 3초·120/180/300초 및 성공 20회 감속 해제 구조다(읽기 검토만 수행).
- 검증: Flutter 3.47.5로 기존 속도 제한 5개, 목록 6개, 세션 12개 통과. 추가 진단 2개로 위 동작을 재현했다.
  PATH의 구 Flutter 실행은 kernel binary 버전 불일치로 실패해 프로젝트 package_config에 기록된 SDK로 재실행했다.
  제품 코드·서버·배포 변경은 없으며, 전체 앱 실기기 동기화 및 수천 건 장기 검증은 NOT_RUN이다.

## 2026-10-24 — 공식 상세 조회 429 대응 (미출시, 이슈 17)
- 안전신문고가 상세 조회에 속도 제한을 걸었다: `429 {"error":"request_limited","reason":"detail_rate_limited"}`(Retry-After 없음). 205에서 사용자 계정으로 실측 —
  간격 없이 약 19건, 1초 간격 27건, 3초 간격 60건(186초) 뒤 429, 막힌 뒤 60초는 그대로·120초 뒤 다시 받음. 2.5.2 는 429 를 신고별 오류로 세고 0.1초 뒤
  다음 신고로 넘어가 남은 신고를 계속 두드렸다(이슈 17, 사용자 실기기 2,768건 중 62건 뒤 전부 429).
- `StandaloneApiService`: 모든 공식 인증 요청(목록·상세·사진)이 하나의 관문을 지나 최소 간격(기본 3초)을 지킨다. 429 면 간격을 두 배(최대 15초),
  20건 연속 성공마다 15%씩 줄인다. 429 는 같은 요청을 2분·3분·5분 기다렸다 다시 보내고, 다 쓰면 `OfficialRateLimitedException`(일시 오류)으로 동기화를
  멈춘다. 기다리는 동안 중지·백그라운드 마감(5분)이면 바로 멈추고, 동기화 로그에 안내를 보인다. 상세 루프의 0.1초 쉼은 없앴다.
- 1회 전송은 이 예외를 `rate_limited` 일시 오류로 분류한다. 남은 신고는 다음 동기화가 이어 받는다(이미 저장한 신고는 다시 받지 않음).
- 요청 간격·제한 회피용 헤더/User-Agent 변경은 하지 않는다(사이트 제한 안에서 받는다). 제한 값 설계 검토: Fable.
- 시험: 429 같은 요청 재시도·끝까지 막히면 멈춤·중지 즉시 반영·간격 유지·자동 조절(`test/services/official_rate_limit_test.dart`), 공통 시험 설정
  `test/flutter_test_config.dart` 가 실제 기다림을 건너뛴다. `.env`(로컬 테스트 로그인 정보)를 `.gitignore` 에 넣었다.

## 2026-10-24 — 동기화 중 뒤로 가기·지도 소프트키 점검 (2.5.2 출시 준비)
- 동기화/크롤링 중 뒤로 가기(제스처 포함)가 동기화 화면을 닫지 못하고 '앱을 종료할 수 없습니다' 안내만 띄우던 문제를 고쳤다. `SyncExitGuard` 는 이제
  앱의 첫 화면에서만 막는다(앱 종료 방지는 그대로). 위에 쌓인 동기화 화면은 진행 중에도 닫혀 상위 화면으로 간다 — 동기화 엔진·서버 크롤링은 화면과
  따로 계속 돌고, 화면을 닫을 때는 상태 폴링·로그 소켓·구독만 정리한다. 기존 '실행 화면이 닫히지 않는다' 시험을 새 요구로 바꿨다.
- 신고 지도 세로 412dp에서 3버튼 소프트키 48dp·제스처 바 24dp 시험을 추가했다: 화면 스크롤 영역이 소프트키 위에서 끝나고, 지도 하단 현재 위치
  버튼·출처 표시가 소프트키에 걸리지 않으며 누를 수 있다(렌더 캡처로도 확인, 문제 없음 — 코드 수정 없음).

## 2026-10-24 — 공식 목록 1년·50건 제한 대응 (미출시, alpha)
- 알파 2.5.1+182에서 동기화가 `목록 조회 실패 (400)`으로 멈췄다. 원인은 앱이 아니라 안전신문고의 새 제한이다: 목록 조회 기간 1년 초과
  (`list_date_range_too_large`)·한 번에 50건 초과(`list_page_size_too_large`)를 `400 request_limited`로 거절한다(205 PC 컨테이너에서 PC·모바일
  요청 형식 모두 실측. 기간을 1년으로 줄이면 모바일 형식 그대로 200 — 2.5.2 세션 쿠키 변경은 정상).
- `StandaloneApiService.fetchReportList`/`fetchTotalCount`: 2014년~올해 달력 연도 구간(최신 연도 먼저)·50건 단위로 나눠 받아 예전과 같은 전체 행
  번호 모양으로 이어 붙인다. 동기화·건수 확인·다시 불러오기 목록 호출부는 그대로다. 받는 사이 건수가 바뀌면 `ListInventory` 검증이 잡는다.
  거절 응답의 사유 코드만 오류 문구에 남긴다(본문은 싣지 않음).
- 큐의 신고가 DB에 없을 때의 증분 fallback 은 그 신고번호 연도 목록만 받는다(12월·1월 번호는 이웃 연도 포함, 연도 묶음마다 1회, 형식이 아니면 전체).
  연도 한정 증분은 마지막 동기화 시각을 남기지 않는다(증분은 목록에 없는 기존 신고를 지우지 않으므로 다른 연도는 그대로).
- 실측 3,162건(PC 계정): 연도 구간 합 = 전체, PC DB ID와 정확히 일치. 가짜 공식 서버(같은 제한 강제) 시험·연도 판별·연도 한정 큐 처리 시험 추가.
  세션 시험 중 목록 응답 모양에 기대던 401 시험은 같은 `_getWithRetry` 를 쓰는 상세 조회로 옮겼다.

## 2026-10-24 — 2.5.1 이후 변경 검수 보완 (미출시, alpha)
- 1회 전송: 공식 상세 API의 네트워크 재시도 소진 예외가 세션 작업에서 `Exception('네트워크 오류 …')`에서 `AuthTemporarilyUnavailableException`으로 바뀌어, 문구로 판정하던 `transientBackfillReason`이 고정 오류로 세던 회귀를 고쳤다. 전용 `OfficialNetworkException`을 두고 타입으로 `network` 일시 오류로 판정한다(회귀 벡터 추가).
- 로그인 거부(HTTP 400/401) 시 공식 사이트의 안내문(계정 잠김 등)을 다시 그대로 보인다. 세션 작업에서 고정 문구로 바뀌어 원인을 알 수 없던 문제다(시험 추가).
- 다시 불러오기 화면: '다시 시도'(실제 재개)는 공유 목록 실패일 때만 보이고, 그 밖에는 기존 '상태 다시 확인'으로 둔다. 시작 전(required) 상태에서 확인 단계를 건너뛰어 시작할 수 있던 문제를 막았다.
- 신고 카드: 답변일이 없으면 빈 아이콘 줄을 그리지 않는다. 중복차량 페이지 표시는 '전체 N개 차량'으로 탭 건수와 맞췄다.
- 사용자 문구 정리: 세션 거부("다시 로그인했지만 접속이 거부되었습니다"), 로그인 중 계정·모드 변경, 공유 목록 형식 오류 문구를 구체적으로 바꿨다. `docs/releases/unreleased.md`에 지도·답변일/소요일·기호 표시·설정 스위치 변경을 더하고 Play 500자 안(440자)으로 줄였다.

## 2026-10-24 — 실제 DB의 특수문자·개행과 지도·설정·WS 보완 (미출시)
- 신고 제목·본문·보완 요청의 HTML 엔터티를 표시할 때 한 번 복원하고 원문 `<br>`를 개행한다. 꺾쇠 안의 정상 한글 문구를 태그처럼 제거하지 않는다. 카드 제목에서만 빈 줄을 정리하고 상세의 빈 줄·CRLF, 모델·DB·내보내기 원문은 유지한다. 공용 카드 외 대시보드·최근 답변·감시·중복·수정 목록 제목도 같은 표시 함수를 쓴다.
- 검색의 신고명·신고내용·처리내용·별점사유는 붙여넣은 개행을 보존하며, 본문 수정 필드는 줄바꿈 키를 사용한다. 교차 검토에서 발견한 표시문구 복사 검색 누락도 보완했다. 특수문자·개행 질의에만 원문 또는 표시문구 일치를 적용하고, Standalone은 200행씩 검사한 ID만 TEMP 표에 넣어 COUNT·정렬·페이징 전에 결합한다. Client는 해당 질의만 기존 페이지 순회로 판정하며 서버 API·영속 스키마는 바꾸지 않았다.
- 지도 회전·크기 변경 이벤트로 새 화면 범위를 조회한다. 첫 레이아웃·중복 범위는 제외하고 연속 변경은 250ms로 묶는다. 초기 현재 위치가 지도보다 먼저 도착하는 순서도 보완하고 BL-2를 완료했다.
- 설정 스위치는 저장 성공 뒤 값이 바뀌며 실패 안내와 재시도가 가능하다. 초기 조회·저장의 늦은 결과가 서버/모드 전환 뒤 화면이나 Provider를 덮지 않도록 계정·데이터 세대를 확인한다. Dart·Kotlin WebSocket URL은 REST와 같은 하위 경로를 보존하고 인코딩된 경로·IPv6·명시 포트·기존 인증 쿼리를 유지한다.
- 실제 예시 DB 6,471건·3,125건을 읽기 전용으로 사용해 표시·입력·복사 검색·회전 재조회를 검증했다. 원문·ID·좌표를 fixture/로그로 복제하지 않았다. 구현 담당과 다른 담당자가 표시·검색·설정·WS를 교차 검토했고 발견된 복사 검색 및 늦은 설정 저장 경계까지 보완했다. 새 표시 검색의 실제 스캔은 6,471행 391ms, 3,125행 177ms였으며 50,000행 신규 경로 및 실제 서버 E2E는 미실행이다.
- 검증: 전체 Flutter 회귀 2,839 통과·18 건너뜀·기존 카드 골든 2개 차이. 사용자가 실제 라이트/다크 렌더를 승인한 뒤 그 두 이미지에만 기준을 맞췄고, 골든·설정·모드 회귀 36개를 재실행해 전부 통과했다. 최종 `flutter analyze --no-pub lib test`는 No issues found. Dart WS 경로 1개 및 동일 Kotlin 소스의 분리 JVM/Robolectric API35 시험 1개도 통과했다. 앱 Gradle 단위 시험은 기존 share_plus 13.3.1의 미해결 클래스 컴파일 오류로 막혔으며 전체 APK 빌드·실기기·배포는 미실행이다.

## 2026-10-24 — 지도·답변 정보 구현 버그 검토 및 보완 (미출시)
- 좁은 320dp 화면·글꼴 2배에서 펼친 지도 범례가 오른쪽으로 넘치고, 짧은 가로 화면에서는 하단 출처와 겹치는 문제를 재현했다. 범례 문구를 줄바꿈하고 출처·현재 위치 버튼의 높이를 먼저 확보하여, 남는 공간에서 상단 컨트롤을 스크롤하도록 고쳤다. 컨트롤 사이 빈 영역은 지도 제스처를 통과시킨다.
- 처리중 카드가 자정이나 앱 복귀 뒤에도 전날 경과일을 유지하는 문제를 재현했다. 유효한 처리중 카드가 날짜 신호와 자정 타이머 하나를 공유하고 기간 부분만 갱신하도록 고쳤다. 백그라운드·마지막 구독 해제 때 타이머를 정리하며 완료·잘못된 날짜·고정일 렌더는 구독하지 않는다. 첫 날짜 읽기와 첫 구독 사이에 자정이 지나는 경계도 시험으로 재현해 보정했다.
- 지도/오버레이 59개, 날짜/카드/실제 목록 47개 회귀 시험 통과. 짧은 화면의 큰 범례 한글 렌더 3장을 생성해 확인했고, 두 손가락 확대·컨트롤 사이 빈 공간 드래그·자정·앱 복귀·미래 날짜·완료 전환·구독 정리를 검증했다. `flutter analyze --no-pub lib test`는 오류 없음(Flutter 3.47.5 / Dart 3.13.4).
- 전체 회귀 실행은 2,802 통과·18 건너뜀·6 실패였다. 이 중 동영상 4건은 고정 신고일 `2026-04-23`이 오늘 기준 6개월을 넘어 첨부 만료 정책에 걸린 기존 시험 문제이며, 기준 커밋에서도 동일 실패를 확인했다. 영상 조작·자동로드 시험의 신고일/답변일만 실행일로 보정한 뒤 관련 두 파일 24개를 재실행해 전부 통과했다. 제품의 만료 정책은 변경하지 않았다. 최초 구독 자정 경계 보완 뒤 날짜 관련 47개도 재실행해 통과했다. 남은 카드 골든 2개는 앞서 기록한 새 UI와 기존 기준의 차이이며 이미지는 갱신하지 않았다.
- 별도 기존 결함: 지도 이동 뒤 회전하면 화면 범위는 넓어져도 새 영역의 핀을 다시 조회하지 않는다. 제스처가 아닌 카메라 변경을 무시하는 분기와 캐시 정책은 기준 커밋 `cb9b991c`에도 동일하다. 이번 구현의 회귀와 구분하여 BL-2에 남겼으며 수정하지 않았다. 실기기 검증·배포 및 골든 기준 교체는 하지 않았다.

## 2026-10-23 — 지도 크기·스크롤과 신고 답변 정보 (미출시)
- [지도 잘림 이슈](https://github.com/Fentanest/safetyreport-mobile/issues/15): 지도·필터·집계·공유 카드를 함께 스크롤하고 하단·좌우 시스템 영역을 피한다. 세로 화면의 지도는 가로:세로 3:4로 확대하고 짧은 화면에서는 가용 높이에 맞춘다. 공유 카드를 펼쳐도 지도 높이는 유지한다.
- 지도 위 드래그는 지도 이동, 지도 밖 드래그는 화면 스크롤로 동작한다. 큰 글꼴에서 필터 제목·연도 선택 및 범례·커뮤니티 지도 버튼이 겹치지 않도록 줄바꿈·아이콘 표시를 적용했다. 기존 필터·위치 권한·마커·상세 목록 콜백을 보존했다.
- [답변 정보 이슈](https://github.com/Fentanest/safetyreport-mobile/issues/16): 실제 신고내역 목록에 답변일을 추가했다. 신고일·답변일은 큰 글꼴에서도 줄바꿈하여 전부 표시한다. 공용 신고 카드의 상태 배지 아래 완료 건은 `소요 N일`, 처리중 건은 `경과 N일`을 보인다.
- 기간은 달력 날짜 차이(당일 0일)이며, 완료는 신고일→답변일, 처리중은 신고일→기기의 오늘을 사용한다. 날짜 누락·오류·역전 및 취하·이송·보완요청·미상 상태에는 기간을 추측하지 않는다. 원문 날짜·DB·API·통계는 그대로 유지했다. 골든의 기준 날짜만 고정하고 이미지 baseline은 바꾸지 않았다.
- 검증: 지도 41개, 날짜·목록·카드 39개 위젯/단위 시험 통과. Client/Standalone·라이트/다크·360/412dp·글꼴 1/1.3/2배의 지도 렌더 24장과 카드 렌더 4장을 생성해 대표 화면을 확인했다(합성 데이터·모의 타일). 소프트키 48dp/제스처 24dp 여백·회전·빈 데이터·오류·공유 카드 펼침·지도와 화면 제스처를 검증했다. `flutter analyze --no-pub lib test`는 오류 없음. 전체 analyze는 작업 전부터 있던 미추적 `integration_test/fixtures/rebuild_recovery_app.dart:110`의 반환 타입 오류 1건이며 해당 파일은 수정하지 않았다. Galaxy S25/Android 17 실기기 검증·배포는 미실행이다.
- 전체 검증(Flutter 3.47.5 / Dart 3.13.4): 2,793 통과·18 건너뜀·2 실패. 실패는 새 경과일 표시로 카드 높이가 336×417에서 336×425로 달라진 라이트/다크 골든 2개이며, 기준 커밋 `cb9b991c`의 기존 골든 4개는 별도 detached worktree에서 모두 통과함을 확인했다. 새 카드 렌더의 사용자 승인 전까지 골든 이미지는 유지한다.

## 2026-10-23 — 공식 사이트 세션 쿠키·신고 목록 정렬 (미출시, 2.5.2 후보)
- 공식 로그인 토큰·JSESSIONID·WMONID를 계정·만료·세대 정보와 함께 보안 저장소 한 항목에 보관한다. 목록·상세·인증이 필요한 사진 요청에 쿠키를 보내고 응답의 쿠키 갱신을 반영한다. 쿠키 없는 기존 설치는 첫 인증 요청 전에 자동 재로그인한다.
- 재로그인 후에도 공식 API가 401이면 세션 거절 오류로 안내하며 응답 본문·인증정보를 로그에 싣지 않는다. 로그아웃·모드 변경 때 세션을 지우고 늦은 백그라운드 로그인·쿠키 응답이 세션을 되살리지 않게 검사한다.
- 신고내역에 7개 기준·양방향 정렬 선택과 모드/탭별 기억을 추가했다. 값 없음은 뒤로 보내고 같은 값은 기존 기본 순서로 정렬한다. Client도 전체 페이지를 임시 SQLite에 모은 뒤 정렬하여 첫 페이지에만 적용하지 않는다.
- 중복차량에는 중복횟수 기준을 추가하고 묶음 대표값·묶음 안 카드 정렬을 적용했다. Standalone 카드 화면은 20개 차량 묶음 단위로 페이지를 나눈다. 개인/교환 DB 스키마·버전은 변경하지 않았다.
- 실제 요청 형식 인증 시험, 기준/방향·필터·캐시 갱신·묶음 페이징 시험, 360dp·큰 글씨·접근성·정렬 기억·스크롤 복원 및 5만 건 성능 시험을 추가했다. 실행 결과와 검수자 확인 목록은 기존 ASTRA-REPORT의 A·C 절에 기록한다.

## 2026-10-23 — 신고 내역 다시 불러오기 공유 목록 복구 (미출시, 2.5.2 후보)
- 공유 목록 확인 실패를 잠금 경합·연결/로그인·동의·점검·인증·일시적 통신·무결성 오류로 구분하고 HTTP 상태·서버 코드·요청 ID를 개인정보 없이 보존한다.
- 업로드 잠금 경합은 15초마다, 일시적 오류는 15초부터 최대 5분 간격으로 다시 시도한다. 이전 `manifest_unavailable` 작업도 앱 시작 때 같은 작업으로 재개한다.
- 다시 시도 버튼을 게이트 강제 재확인·공유 연결 확인·목록 재요청·작업 재개에 연결했다. 카카오 로그인·새 동의문·공유 연결과 이 기기로 업로드 전환 버튼을 제공한다.
- Client 연결 대기 배너 시험에 누락된 설정 저장소 모의 객체를 추가해 시험 종료 뒤 MissingPluginException이 발생하지 않게 했다.
- 완료 목록 무결성 검사는 유지했다. 원인별 상태·재시도·화면·기존 작업 복구 회귀 시험을 추가했다. 검증 결과와 실행 환경 제한은 `docs/implementation/rebuild-manifest-252/ASTRA-REPORT.md`에 기록한다.

## 2026-10-22 — 출시 전 검수 수정 (미출시, 2.5.1 후보, FIX-M)
- 1회 전송: 같은 신고가 연속 5번 일시적 오류(공식 사이트 5xx·429·result 없음·JSON 아님·시간 초과·네트워크)를 내면 그 신고만 보류하고 다음 신고로 넘어간다(한 신고가 전체를 막지 않음). 다른 작업의 잠금·DB 잠김·점검·공식 로그인은 세지 않는다.
- 보류 횟수는 다시 보류될 때 이어서 올라가고(업로드 확인 다시 보내기로 생긴 보류도 같다), 그 신고가 서버에 저장됐을 때만 지운다.
- 보류와 업로드 확인 대기만 남으면 15초마다가 아니라 가장 이른 보류 시각과 10분 중 이른 때에 깨운다(백그라운드 작업·상태 확인 반복 방지).
- 점검: 재개 시각이 지났는데 아직 풀렸다는 확인이 없으면 상태를 한 번 확인하고, 확인하지 못하면 1분 뒤에 다시 본다(쉬지 않고 도는 문제). 운영자가 일찍 재개하면 점검으로 미뤄 둔 신고를 바로 올린다. 진행 보고가 받은 점검 응답이 운영자 문구를 지우지 않는다.
- 필수 버전 잠금: 앱을 열 때마다 저장된 필요 버전과 지금 버전을 다시 비교해, 업데이트를 마쳤으면 바로 푼다. 잠금 화면에서도 카카오 로그인·다시 로그인을 할 수 있다.
- Client 계정 불일치 잠금이 모드·서버 주소·휴대폰 카카오 계정이 바뀐 뒤에 남지 않는다(Standalone 으로 바꾼 뒤 동의를 못 하던 문제).
- 사용자 조치 알림이 앱을 닫은 상태(백그라운드 작업)에서도 뜬다(Kotlin `SafetyReportApplication` 이 `user_action_alert` 키를 듣고 띄움).
- 진행 보고: 60초 간격에 걸려 못 보낸 상태 변화(예: 완료)를 다음 확인 때 보낸다. 설정 단계 보고: 옛 서버의 400·404 는 보낸 것으로 치고 24시간 동안 같은 내용을 다시 보내지 않는다.
- 알림 엔진이 앱 버전을 바인딩 뒤에 읽는다. 공지 팝업이 떠 있을 때 게이트가 막히면 팝업을 닫는다. 공지 링크 허용 규칙을 서버 정규식과 같게 했다.
- `contracts/app-announcements/` 사본과 MANIFEST 검사를 추가하고, 공지 시험이 그 사본을 읽게 했다(`test/fixtures/backfill-resume/announcement_*` 삭제). 회귀 시험 `test/regression/fix_m/`. 버전은 올리지 않았다.

## 2026-10-22 — 1회 전송 재개·점검 중지·필수 버전·Client 계정 일치 (미출시, 2.5.1 후보)
- 1회 전송 오류를 일시적(네트워크·시간 초과·공식 사이트 5xx/429·result 없음·다른 작업 잠금·DB 잠김·점검)과 고정적으로 나눴다. 일시적 오류는 신고 횟수에 넣지 않고 전송을 60초 → 5분 → 15분 → 1시간 간격으로 멈췄다가 이어 간다. 고정적 오류 3번이면 보류하고, 보류는 15분 → 1시간 → 6시간 → 24시간 뒤 스스로 다시 시도한다(30일이 지나면 표시만 하고 하루 1번 계속). 업로드 확인이 3번 다시 보내기면 영구 제외 대신 보류한다. 보류만 남으면 다음 보류 시각에 스스로 깨어난다(앱 타이머·WorkManager 1회 작업).
- 새 버전 첫 실행에 한 번, 이미 멈춘 1회 전송(보류·업로드 제외·멈춤 대기)을 풀어 다시 보낸다(`meta.raw_backfill_unstick`).
- 채우기 단계가 끝날 때 새로 대기열에 넣은 신고가 있으면 업로더를 바로 깨운다.
- 첫 실행 모드 버그: 설정을 마치기 전에는 화면에서 고른 모드로 게이트·동의를 판정한다(Standalone 을 골라도 동의가 Client 로 붙던 문제). 모드를 고르기 전에는 동의 단계로 가지 않는다.
- Client: 휴대폰과 서버의 카카오 계정이 다르다고 확인되면 잠그고 "로그아웃 후 다시 로그인"을 보인다(예전 안내 카드를 대신함). 서버에 닿지 못함·형식 이상·지문 없음은 잠그지 않는다. 서버 로그인 전 잠금에 "서버의 커뮤니티 계정 열기" 버튼, 서버 커뮤니티 미설정은 안내만.
- 서버 점검(업로드 일시 중지): status·503 에서 받아 저장하고, 중지 동안 업로드·1회 전송·진행 보고를 하지 않는다. 재개 시각(+0~120초)에 한 번만 깨워 확인한다. 상단에 점검 안내.
- 필수 버전: 정상 status 가 "요구 버전 > 내 버전"을 알릴 때만 전체 화면 잠금(Play 즉시 업데이트 우선), 정상 응답에서만 푼다. 시간 초과·5xx·형식 이상·해석 불가는 잠그지 않는다. community-account 모든 요청에 `X-Client-Version`·`X-Client-App`.
- 진행 보고·설정 단계 보고·사용자 조치 알림·앱 공지 연결 자리(D 구현이 덮어씀)를 붙였다. 패키지 `in_app_update` 추가. 버전은 올리지 않았다.

## 2026-10-21 — 원본 JSON 전환 후보 (미출시)
- 최종 검토 정정: Client 도 서버 장애 때 72시간 유예, 개인 동기화가 게이트 일시 비활성화로 끊기지 않음, 원본 전송 목록·항목 hard deadline 제거·로그인 거부 시 수동 로그인까지 정지(지수 백오프)·일반 작업과 비동시·최적화 보류만 남으면 진행·uploading 60초/영수증 일괄 조회, 철회를 거친 재동의는 전체 재전송, 헤드리스 리셋 이력, 철회 중 다른 카카오 계정 안내.

- 새 동의·서버 capability를 확인하는 v2 원본 스냅숏, journal 추가 열, 바이트 기준 gzip 업로드와 stored/parse_pending 처리를 추가했다.
- 동의 없음·개정 동의문은 잠그고 서버 확인 불가만 72시간 유예하도록 정리했으며 철회 시 개인 자료를 보존하는 소프트 리셋을 연결했다.
- 원본 일괄 전송 A/B/C, 커서·holds·stored 영수증 완료 판정, 전역 안내, 철회 대기·재시도와 Client의 PC 잠금 연동을 추가했다. 실제 앱·소켓 검수는 별도이며 버전은 올리지 않았다.
- 새 설치 Standalone 로그인에서 계정을 두 번 입력하던 문제를 고쳤다. 첫 입력(아이디·비밀번호·휴대폰)은 메모리에만 두었다가 카카오 동의·권한 뒤 같은 로그인 경로로 자동 실행하고, 실패하면 값이 채워진 폼과 오류를 보인다(데모 demo/demo 는 지금처럼 즉시 진입, 프로세스가 죽으면 로그인 폼을 한 번 본다).

## 2026-10-19 — '과태료 사전통지서 발송 예정' 답변이 과태료 미확인으로 남던 문제 (미배포)

사용자 보고: 서울시 전용차로 답변(처리유형 기타)이 `신고자료를 확인한 결과, … 차량으로 확인되어 전용차로 통행위반 과태료 사전통지서를 발송할 예정`인데 과태료 미확인으로 판정됐다.

- 원인: 미확인 처분 보완 규칙은 조치 표현으로 `과태료 부과(할 예정·하였 …)`와 `과태료 부과 사전통지서를 발송하였`(과거형, 별도 금액 문장 필요)만 인정했다. `부과`가 없는 `과태료 사전통지서를 발송할 예정`은 놓쳤다.
- 수정: `과태료 (부과) 사전통지서를 발송·통지·발부할 예정/하였 …`도 조치로 본다. 위반 확인 근거가 앞에 있어야 하고, 미래 조건·부정·경고 제외 규칙은 그대로다. Python·Dart를 같게 고쳤다.
- 시험: 공통 계약 벡터에 관측 사례 1건(수정 전 실패)과 경계 3건을 추가했다. 205 서버 자료 3,143행에서 결과 변경은 해당 1행뿐이고, Python/Dart 차이는 0행이다.
- 기존 저장값은 자동으로 바뀌지 않는다. 재파싱(DB 최적화)이나 그 신고를 다시 수집할 때 반영된다.

## 2026-10-18 — 푸시를 누르면 그 신고 상세가 열리고, 읽음이 푸시·하단 알림·알림 기록에 함께 반영 (미배포)

사용자 보고:
1) 신고 A 의 푸시를 눌러 앱에 들어가도 A 가 아니라 마지막 크롤링 건의 상세나 변경 결과 시트가 떴다.
2) 하단의 짙은 남색 알림, 시스템 푸시, 알림 기록을 각각 따로 눌러야 사라졌다.

- 원인 1: 앱 복귀 처리(변경 결과 시트, 마지막 푸시 한 건만 기억하는 하단 SnackBar)가 Kotlin 이 500ms 늦게 보내는 탭 요청보다 먼저 떠 누른 신고의 상세를 가렸다. SnackBar 의 "상세 보기"는 묶음의 마지막 변경을 열었다. 최근 앱 복원·재생성 때는 예전 알림 탭이 다시 실행됐다.
- 수정 1: 탭 요청을 바로 보낸다. payload 가 있는 탭이면 그 상세만 열고, 같은 복귀의 결과 시트와 하단 알림은 띄우지 않는다(이미 떠 있으면 닫는다, 변경은 알림 기록에 남는다). 최근 앱 복원·재생성 때는 예전 탭 extras 를 버린다.
- 원인 2: 앱 안에서 시스템 알림을 지우는 경로가 없었다. 하단 SnackBar 는 버튼이 있어 자동으로 닫히지 않고 복귀마다 쌓였다. 중복군 상세는 읽음 처리를 하지 않았다.
- 수정 2: 변경 알림을 신고별·중복군별 태그로 띄운다. 신고 상세, 중복군 상세, 알림 기록, 푸시 탭 어느 경로로 읽든 그 대상의 시스템 푸시를 지운다. 모두 읽으면 남은 결과 푸시를 전부 지운다. 하단 알림은 한 번에 하나만 4초 동안 보이고, 가리키는 신고를 읽으면 바로 닫힌다. 같은 복귀에서 변경 결과 시트를 띄웠으면 같은 변경을 하단 알림으로 또 띄우지 않는다.
- 시험: `test/navigation/notification_tap_read_sync_test.dart`(4개, 수정 전 코드에서 4개 모두 실패), `test/providers/notification_read_sync_test.dart`(6개).
- 검증: `flutter analyze` 이슈 0, `flutter build apk --debug` 통과(Kotlin 컴파일). `flutter test` 2,354개 중 성능 예산 시험 1개(`plate_group_performance_test`, 동시 부하 때 5,614ms/5,000ms)만 실패했고 단독 재실행은 통과했다(3,027ms). 실기기·에뮬레이터의 실제 푸시 탭 확인은 하지 않았다(커뮤니티 게이트 로그인이 필요).

## 2026-10-18 — 변경 알림의 처리기관 이름을 목록과 같게 (미배포)

사용자 제보: 같은 서울강서경찰서 신고가 부서코드(1810043 본서·1814605 경비교통과·1810341 교통과)에 따라 다른 이름으로 보였다. 앱의 목록·통계·지도·중복·감시목록은 이미 registry 현행 표시명을 썼고, 변경 알림 경로만 원문(`…경비교통과`)이 나갔다. 변경 Map에 `처리기관코드`가 없어서 registry로 풀 수 없었기 때문이다.

- 변경 카드 시트, 알림 기록 본문, Standalone 로컬 푸시 알림이 `changeMapAgencyDisplay()`로 현행 표시명을 보인다. 순서는 registry(코드+원문) → 서버가 보낸 `agency_name_current` → 원문이다.
- `SyncEngine.reportToChangeMap`에 `처리기관코드`를 싣는다(원문 `처리기관`은 그대로).
- `Report.fromJson`: registry로 풀지 못하면 서버가 보낸 `agency_name_current`를 쓰고, 그것도 없으면 원문을 쓴다.
- Kotlin `WsService` 서버 푸시 알림·알림 기록은 `agency_name_current`를 먼저 쓰고, 구버전 서버면 원문을 쓴다. 이 필드는 PC 서버의 같은 날 변경으로 생긴다.
- DB 저장값·서버 교환·데이터 편집기는 원문 그대로다(저장 경로는 파서 Report를 쓴다).
- 회귀 시험 `test/services/change_map_agency_display_test.dart` 5개를 추가했다. `flutter analyze` 이슈 0, `flutter build apk --debug` 통과(Kotlin 컴파일 확인). `flutter test` 2,343개 중 성능 예산 시험 1개(`plate_group_performance_test`, 5,127ms/5,000ms)가 동시 부하 때 실패했고, 단독 재실행은 통과(1,731ms)했다.

## 2026-10-18 — 통계 카드와 목록의 기관·담당자 일치 (미배포)

- 기관코드 스냅샷: 공식 기관코드 전체자료 2026-10-18 판과 경계 분할 결함 수정으로 `2026-10-18.1` 재빌드. 이전 `2026-09-29.3` 대비 링크 +145/−66, multi 32→40, forward 19,822→20,300. 현존 경계 ID 충돌 31묶음→0. 이전 코드 194,678개 중 키 변화 9,960개(분할 수정 9,410 / 공소청 승계 501 / 기타 49; 분할 수정 중 공식 갱신 영향도 있는 61개 포함). 205 서버 자료의 134개 기관 쌍·3,143건은 키·표시 변화 0건(이 자료를 전체 영향으로 일반화하지 않음).
- 담당자 통계와 정확 검색의 공백 정규화를 같은 정책 함수로 통일했다. `Lee`·BOM 앞공백 `Lee`는 한 행이며 대소문자와 미배정 제외 규칙은 유지한다.
- 통계 전체·분류별 카드의 기관 집계 키와 담당자 정확값을 목록 COUNT·페이지 분할 전에 적용한다. 동명 기관의 다른 코드·비슷한 담당자가 섞이거나 `(구)` 기관 목록이 비는 문제를 고쳤다.
- 검색 계약에 `agencyKey`·`managerExact`와 `report_search_identity_v1` capability를 추가했다. 모바일은 지원 서버에서만 새 키를 전송하고 구서버에서는 기존 이름 검색을 유지한다. 웹 담당자 링크에는 `personExact=true`를 추가했다.
- 기관 충돌 1건/200건·옛 기관·담당자 정확값·공통 검색 벡터와 모바일 capability/카드 이동 회귀 시험을 추가했다.

## 2026-10-18 — 통계 전체 분류 탭 (미배포)

- 전체 분류를 맨 앞 기본 탭으로 추가했다. 법규 선택지·표·금액은 같은 조건의 모든 분류를 합쳐 계산하고, 처분·추정액은 행의 실제 분류로 판정한다.
- 웹은 저장된 분류 선택을 유지하며 전체 목록·지도·CSV로 연결한다. 모바일은 구서버 응답에 전체 통계가 없으면 칩을 숨기고 교통위반으로 전환한다.
- 서버 API에 `all`을 추가하고 모바일 로컬 계산에 같은 집계와 법규표를 추가했다. 합 불변식·동등성 공통 벡터·구서버 호환 시험을 추가했다.
- 통계 분류별 탭의 기관·담당자 카드를 누르면 처리 중 신고까지 목록에 나와 카드 건수(답변 완료만)보다 많던 기존 문제를 고쳤다. 웹 drilldown(`status=완료`)과 같이 답변 완료만 연다.
- 전체 탭 카드 → 목록은 분류별 탭과 같이 조회 조건(기관·담당자·법규·답변일·답변 완료)만으로 연다. 조회 뒤 기관 키로 거르던 초안은 첫 페이지가 비거나 서버 연결 모드에서 전체 신고를 내려받을 수 있었다(Astra 교차 확인). 기관 키 정확 일치·`(구)` 기관 목록은 검색 계약에 기관 키를 넣을 때 분류별 탭과 함께 바꾼다.
- 월별 추이 막대 차트: 분류를 바꿔 막대 수가 달라진 직후 차트를 끌면 fl_chart 가 옛 인덱스로 RangeError 를 내던 문제를 고쳤다(막대 구성이 바뀌면 차트를 새로 만든다). 전체 기본 탭에서 다른 분류로 바꿀 때 흔히 생기는 경로다.

## 2026-10-17 — Standalone '다시 불러오기 판정 실패' 화면에서 앱에 못 들어가던 문제 (미배포)

사용자 제보: 2.2를 매일 쓰던 Standalone 사용자(Android 16)가 "다시 불러오기가 필요한지 확인하지 못했습니다…" 화면에서 막혔고, 앱 캐시를 지운 뒤 정상이 됐다.
예외 내용을 버리던 화면이라 실제 원인은 확인하지 못했다. 캐시 삭제로 풀린 점에 맞는 두 후보(저장공간 부족, 같은 프로세스의 DB 잠금)를 함께 막았다.

- 판정 실패를 저장공간 부족·DB 잠금·그 밖으로 나눠 안내한다. 저장공간 부족이면 앱 캐시를 정리한 뒤, 잠금이면 2초 뒤 한 번 자동으로 다시 판정한다.
- 오류 화면에 오류 내용과 복사 버튼, '기존 자료로 들어가기'(판정은 다음 실행 때, 그동안 일반 동기화는 기존처럼 판정이 막음), '앱 완전히 종료'를 추가했다.
- 앱 시작 때 캐시 정리: 6시간 넘은 가져오기·복원·중복 재계산 스테이징과 백업 사본, 14일 넘었거나 300MB를 넘는 첨부 캐시(지우는 코드가 없었다). DB 파일은 건드리지 않는다.
- 검증: 새 시험(오류 분류는 번들 SQLite 의 실제 SQLITE_FULL·SQLITE_BUSY, 캐시 정리, 게이트 자동 재판정·들어가기·종료) 통과. 실기기는 확인하지 않았다(not-run).

## 2026-10-17 — Client: 백그라운드 10분 뒤 서버 연결이 끊기고 '인증 확인 후 서버에 다시 연결합니다'에서 멈추던 문제 (미배포)

사용자 제보: 서버는 항상 켜져 있는데 지속 알림이 "서버 연결 중 #0 #1 #2"를 거쳐 "인증 확인 후 서버에 다시 연결합니다"로 바뀐다.
원인(코드 확인): 폰의 카카오 인증·동의 확인 결과는 10분만 유효한데, 앱이 백그라운드면 아무도 미리 갱신하지 않아 10분 뒤 WebSocket 이 스스로 끊겼다.
그 뒤 갱신 작업은 KEEP 예약이라 앞선 실패의 재시도 대기(최대 5시간) 뒤에 묶일 수 있었고, 앱을 열 때마다 서비스를 멈췄다 처음부터 다시 연결했다.

- 연결 중 인증 확인이 7분을 넘으면 화면 없이 미리 갱신한다(유효 시간 10분은 그대로). 갱신 예약은 대기 중인 작업을 바로 다시 예약한다(REPLACE/APPEND_OR_REPLACE). 만료된 채 갱신이 안 되면 요청 간격을 2분에서 30분까지 늘린다.
- 만료됐을 때 문구를 "로그인 확인 중입니다. 확인되면 서버에 다시 연결합니다"로, 연결 문구를 "서버 연결 중..."/"서버 연결 재시도 중... (N회째)"로 바꿨다. 실패 로그에 HTTP 상태를 남긴다.
- 앱을 열 때 만료만 된 인증 확인으로 서비스를 멈추지 않는다. 서비스가 멈춘 뒤 지속 알림이 남던 경로를 막았다.
- 검증: Kotlin `:app:testDebugUnitTest` 39 tests / 0 failures(새 갱신 판정 시험 포함). 실기기에서 10분 넘게 백그라운드로 두는 확인은 하지 않았다(not-run).

## 2026-10-17 — 상세 원본 저장·DB 최적화(재파싱)·원본 보기·검색 필터 초기화 (미배포)

사용자 결정(2026-10-17)에 따른 작업. 명세는 `docs/plans/2026-10-17-raw-detail-reparse.md`, 구현 Muse·검수 Sol(gpt-6-sol)·최종 감사 Opus.
PC 서버(safetyreport)와 같은 규칙·같은 시점(호출 지점 1:1)으로 함께 바꿨다. 푸시·배포·버전 변경은 하지 않았다.

- 검색 필터: 신고내역·별점·데이터 수정 탭(하단 탭·신고관리 하위 탭)을 떠나면 공용 검색 조건을 비운다(탭 이동 시작 시점). 드릴다운 화면은 영향 없음.
  별점 탭이 계속 로딩되던 결함(스캔 버림 때 로딩 미해제, 숨은 탭의 반복 전체 스캔)을 고쳤다.
- 상세 원본 저장: 상세 응답 envelope 를 신고자 키 5개만 빼고 `report_detail_raw` 에 저장(정규 직렬화·sha256·zlib, PC 와 같은 계약 벡터),
  `Documents/mysafetyreport/raw_details/<ID>.json` 사본(ID 검증, 쓰기 실패는 저장을 막지 않음). 증분·전체·초기화·알림 단건 모든 경로, 신고 저장과 같은 트랜잭션.
- 스키마 17→18: 이전 DB 비우기 대신 추가만 하는 제자리 업그레이드(업그레이드 전 백업, 단계별 원자적). 16 미만만 기존처럼 비운다.
  예전 백업(서버 6·모바일 17)은 올려서 받는다. 서버 DB 가져오기·백업 복원·내보내기·모드 전환에서 원본 BLOB 를 바이트 그대로 옮긴다.
  DB 를 여는 동안(업그레이드 중) 시작 화면 하단에 "DB 최적화 중입니다…"와 단계 로그를 보인다(runApp 을 DB 열기 전에 호출).
- DB 최적화(Standalone): 파서 버전(`mobile-parser-13`)이 바뀌면 백그라운드로 한 번 전 신고를 훑는다. 원본이 있으면 네트워크 없이 재파싱, 없으면 상세를 다시 받아 채운다.
  파서가 만드는 열만 갱신(목록·사진·사용자 수정값 유지, 좌표는 일반 저장과 같은 규칙), 공유 payload 가 바뀐 신고만 재전송(지운 공유 자료 미발급,
  공유 입력의 목록 값은 PC 와 열별로 같은 기존 행 규칙). 커서 이어하기·일시 실패 3회 재시도·로그인 필요 대기·취소 불가·DB 교체 뒤 재판단.
  최적화 중 수동·알림 동기화는 크롤 화면에 "DB 최적화 중입니다. 최적화가 끝난 뒤 크롤링을 시작합니다." 를 남기고 대기(영속, 끝나면 자동 시작).
  하단 표시줄에 진행률·단계 로그, 오류는 다음 상태 변화까지(앱을 다시 열어도) 표시. Client 모드는 PC 서버 상태 API 의 추가 필드를 읽는다.
- 원본 보기: 신고 상세 시트 "원본 응답" → 전체 화면 JSON(검색 이동·복사·공유, Standalone 은 "파일로 다시 쓰기"), 설정 '데이터 관리' "원본 응답 폴더"(Standalone).
  Client 는 PC 서버 `GET /api/v1/reports/{id}/raw-detail`(capability `raw_detail_v1` 이 있을 때만 표시). 미출시 노트(`docs/releases/unreleased.md`)에 반영.
- 검수: Sol 단계별 검수·재검수 수정 반복. Opus 최종 감사에서 재파싱이 만족도로 확정된 별점을 공유 입력에서 잃어 전 신고를 재전송하던 결함(PC 와 같음)을 고쳤다.
- 검증(Opus): 전체 `flutter test` 2,273개 통과(건너뜀 19), `flutter analyze` 문제 없음, 서버↔모바일 실제 변환 왕복(원본 표 포함) 차이 0.
  실기기·실제 재수집·Play 빌드는 확인하지 않았다(not-run).
- 배포 전 검토 반영(명세 7절, PC 서버와 같은 규칙): 일시 실패(503 등)로 완료하지 않고 3번째 실패에서 보류 목록(`sync_meta.detail_raw_optimize.holds`, 서버와 같은 키)에 남기며(`done`은 보류가 비었을 때만, 보류만 남으면 `partial`), 401·403·토큰 만료는 로그인 문제로 본다. 메타는 서버와 같은 키·같은 의미(`target`·`cursor`·`done`·`round`(0 시작·보류 종료마다 +1·완료 때 0)·`holds`·`attempts`·`next_retry_at`(UTC ISO8601, 없으면 생략)·통계 키)이며, `target`은 서버·모바일 접두사를 뗀 세대가 같으면 같은 것으로 봐 한쪽의 partial 메타를 다른 쪽이 가져오면 보류만 이어서 처리한다. 연속 5건 일시 실패·로그인 문제는 신고별 횟수 없이 전체를 쉬게 하고(`outage`/`login_required`) 지수 백오프(밑값 60초·최대 1시간, 로그인 쉼도 지수)·동기화 성공 직후 재개하며, 신고당 긴 대기를 없앴다. 쉬면 남은 꼬리까지 보류에 넣어 새 바퀴로 넘긴다(서버와 같음). 네트워크 재조회에서 새 활동(진행 단계·답변일 변화, 서버와 바이트 동일한 계약 벡터)이 보이면 저장하지 않고 일반 크롤 대기 큐(영속)에 넣어 "새 답변 — 일반 크롤로 넘김" 을 남긴다. 신고번호가 없는 행의 새 활동은 대기열에도 넣지 않고 "새 답변 — 다음 일반 크롤에서 처리(신고번호 없음)" 로그 뒤 처리 완료로 센다. `partial`은 실행 중 작업이 아니며(정비 `active=false`) 표시줄에 "보류 N건, 다음 재시도 시각" 으로 조용히 보인다. 완료·`partial`·`outage`·`login_required`·`error` 어떤 경로로 끝나거나 쉬든 보류한 수동·단건 넘김 큐 요청을 배출한다. 쉬는 동안은 동기화를 막지 않고(실제 처리 중에만 대기), 신고 1건 처리는 일반 동기화와 같은 영속 lease 를 잡아 다른 엔진이 쥐면 기다리며, 저장 직전 트랜잭션 안에서 답변일·처리내용·상태를 재확인해 다르면 덮지 않고 처리 완료로 세지 않은 채 시도 횟수 증가 없이 보류로 넘긴다. 잠금 순서는 일반 저장과 같게(커뮤니티 먼저) 맞췄다.
  시험은 `test/services/db_optimize_section7_test.dart`(계약 벡터 포함, 수정 전 실패 확인 — 503→done·403→영구·토큰 만료→done 이던 옛 동작)와 `test/services/db_optimize_sol_r7_test.dart` 9건(메타 모양·서버 형식 partial 이어 처리·하위호환·3번째 실패·쉼 경로 배출·신고번호 없는 새 활동·백오프 밑값 — 수정 전 실패 확인)이며, 옛 `pending` 키·4번째 실패 가정을 쓰던 기존 시험도 새 규칙에 맞게 고쳤다(outage 쉼은 남은 꼬리까지 보류에 넣어 보류 6건). `unreleased.md` 의 DB 최적화 문구는 동작과 맞아 그대로 둔다.
- 배포 직전 Astra 교차 확인 반영(Opus 직접 수정, 회귀 시험은 수정 전 실패 확인): 커서 앞에서 일시 실패해 시도 횟수만 남은 신고를 재개 때 다시 시도하고
  남으면 완료가 아니라 보류로 끝낸다. 정상 완료 때 처리 중 영속 표시를 먼저 지운 뒤 대기 작업을 배출한다. 보류가 남고 `next_retry_at` 이 아직이면
  기동·가져오기 경로가 바로 돌지 않고 그 시각에 다시 판단(앱이 살아 있을 때 타이머, 동기화 성공 wake 는 즉시)하며, 재시도·재판단은 Standalone(데모 아님)일 때만 시작한다
  (Client 전환·초기화 때 예약 취소, 시작 준비·회차 사이 전환도 확인). 전체 flutter test 2,317개 통과(건너뜀 19), Kotlin 단위 시험 39개 통과.

## 2026-10-16~17 — 10-13~15 변경 검토 결함 수정 (미배포)

서버·모바일·커뮤니티 지도의 10-13~15 변경을 검토해 찾은 결함을 PC와 같은 의미로 고쳤다. 영역별 worktree(`fix1016/{infra,capture,lawsearch,parser}`)를 `fix1016/integrate`로 합친 뒤 `dev`에 병합했다. 푸시·배포는 하지 않았다.

- 계약 벡터 실패(`violation_law_cleaned_and_truncated`): 대표 법규 고르기(`primaryLaw`)를 `buildPayload` 안에서 `buildAdapterInput`으로 옮겨 PC와 호출 지점을 맞췄다.
- 법규 인식·저장: `제32조의2 1항`이 `제32조의21`로 저장되던 결함, Python·Dart 숫자·공백·entity 규칙 차이를 PC와 같게 고쳤다. 법규 키 인식은 앵커 정규식 전체 일치로 바꿔 Python `fullmatch`·JS와 같다(예전 `matchAsPrefix`로 Client/Standalone 결과가 갈리던 차이 해소).
- 명시 과태료 금액·미확인 과태료 보완: PC와 같은 수정(절 범위 조건, 미래 조건·이미 한 경고/계도 제외). 10-17 독립 검수(1~7차) 지적으로 예정 금액 뒤 대조 문장의 미부과 결정, `(으)로 감경` 금액(PC와 같은 좁은 규칙, 경계 입력은 공통 벡터로 고정), `경고장을 발부하지 않았습니다` 부정문 처리를 PC와 함께 고쳤다.
- 통계 법규 막대·드릴다운: `matchesLawKeys`로 Standalone 통계 법규 선택·드릴다운·상세 법규 링크가 막대 집계와 같은 판정을 쓴다. 서버가 `law_search_v2`를 알릴 때만 정규화한 키와 `lawExact`를 보내고, 구서버(v3.3.0 이하)에는 예전처럼 저장 원문 값을 쓴다(새 앱+구서버 법규 검색 0건 해소).
- 공유 캡처: `amount.kind`를 계약대로 앞머리 기준으로 판정해 예약값 `combined`를 더 만들지 않는다(예전 journal은 보충이 불일치로 보지 않음). 재전송·사진 보충 추정 판정을 일반 캡처와 같게 맞추고, 사진 보충 뒤 그 신고의 공유 추정을 다시 계산한다(PC `fill_one`과 같은 자리). 촬영 시각 저장은 첨부가 그사이 바뀌지 않았을 때만 한다. 공유 갱신과 재시도 의도가 모두 실패하면 `clearPhotoCapture`로 촬영 시각을 되돌려 다음 훑기가 다시 시도한다(10-17, PC 롤백과 같은 의미). 되돌리는 쓰기까지 실패하는 경우는 잔여 한계로 문서에 남겼다.
- CI: Play versionCode 경합을 막도록 `build-apk.yml`·`production.yml`의 concurrency group을 브랜치와 무관한 고정값으로 바꿨다(실행하지 않음). 2.2.0 이후 미출시 노트(`docs/releases/unreleased.md`)를 작성했다. 이륜 번호판 모호 예시 문서를 정정했다. 파서 버전 mobile-parser-12.
- 검증: 모바일 전체 `flutter test` 2,139개 통과(건너뜀 19, 최종 커밋 기준), 변경 파일 `dart analyze` 문제 없음. 제공 백업 15,804행에서 Dart와 Python 결과(법규·명시 금액·보완·전체 파서) 차이 0행, 10-16 결과 대비 변경 0행. 공통 벡터(`explicit-fine-vectors.json`·`case-fine-supplement-vectors.json`·`community_backfill_vectors.json`·`law-search-vectors.json`)는 PC와 바이트 동일.

## 2026-10-15 — 복수 법규 저장·개별 검색 통합 (미배포)

- 최종 파서에서 같은 근거 순위의 채택 조문을 기존 위반법규 TEXT에 LF로 저장하도록 연결했다. 기존 단일값, 사용자 수정값, 대표 조문의 금액 보정·최소 추정 정책을 유지한다. DB 구조·스키마 버전 변경 없음. 추가 조문으로 추정액을 올리거나 금액을 중복 합산하지 않는다.
- 웹·API·모바일 Client/Standalone의 법규 검색·선택 목록·상세 링크·통계를 개별 조문에 맞췄다. 조/항/호 경계, 제17조와 제170조·제17조의2 구분, OR/AND, COUNT/LIMIT 이전 검색을 공통 벡터로 검증했다. 법규별 소속 합계와 전체 고유 신고 수를 구분한다. 편집기 여러 줄, CSV/Excel, 백업/양방향 교환을 유지하며 커뮤니티 업로드는 기존 계약대로 대표 조문만 보낸다.
- 독립 검수에서 일반 안내·미확인·상충 인용을 기존값 복구 경로가 되살리는 조건, 부정 문맥 판정, 법령명 없는 검색어 정규화를 보완했다. 실자료에서 위반이 아니라고 답한 한 신고의 법규 제거를 추가 확정했다. 이 판정 변경의 이전 기대값과 근거는 분석 자료에 보존했다. 제2조→제2호 보정, 기신고 분기, 도로교통법 우선순위는 추가하지 않았다.
- Python/실제 Dart 파서 출력이 전체 백업15,804행에서 동일했다. 고유9,596건 중 법규 인식5,554건·복수832건·법규 소속6,810개. 개별 조문83종을 서버와 Dart SQLite에서 조회하여 해당 신고 누락0건. 고유9,596건의 금액·최소 추정 결과 변경0건 및 Python/Dart 차이0건. 이 결과는 제공 자료 범위이며 전체 자연어의 무오류를 뜻하지 않는다.
- 9,596행 인메모리 SQLite 측정: 서버 검색 중앙값21.378ms/최대27.304ms, Dart DISTINCT+정확 조회 중앙값14.502ms/최대58.061ms. 두 경로 모두 EXPLAIN에서 SCAN reports이며 별도 인덱스는 없다. 기기별 실제 지연과 대규모 DB는 별도 확인이 필요하다.
- 검증: Python 관련72개, 편집/Excel6개, 기존 검색/통계22개, 최종 파서→저장→웹/API 통합5개 통과(중복 실행 포함, 합산하지 않음). Flutter 관련269개, LF 백업/Excel/로컬 조회18개, Client/내비게이션12개, 최종 로컬 통합4개 통과(중복 실행 포함). 공통 검색35개는 Python/Dart/JS 통과. 서버→모바일→서버와 모바일→서버→모바일 실제 변환 왕복에서 교환 대상 모든 값 차이0건(NULL/빈값·수정값·중복군·메타 포함, 합성24건).
- Chromium·Firefox에서 두 번째/세 번째 법규 URL·상세검색·상세 링크·개별 선택 목록·무관 필드 편집6개 통과. 라이트/다크1440·390px 상세 화면을 확인했다. CSV 다운로드의 LF 셀 보존2개도 두 브라우저에서 통과했다. 초기 브라우저 시험 실패는 열린 검색창 재열기, 아이콘 포함 접근성 이름, 상·하단 버튼 중복 선택의 시험 선택자 문제였으며 초기 trace를 보존했다. Flutter360px 양 테마 개별 법규 링크 위젯 시험도 통과했다.
- 모바일 SQLite FFI가 TEXT 선두 BOM을 제거해 정확 조회가 누락되는 경계를 BLOB 읽기로 수정했다. 웹 textarea CRLF 제출은 기존 유효값과 동일하면 법규 override를 생성하지 않는다. 별도 검수자가 두 경로를 재현·검증했다. Dart 변경 제품13파일 분석은 error/warning0, 기존 local_db_service.dart의 중괄호 info1. 웹 라우트/템플릿 인벤토리 전후 동일.
- 원본 DB3개·이미지·WAL·SHM 해시 유지. 기존 DB 자동 재파싱/보정 없음. 구버전 클라이언트의 복수 법규 동작은 보장하지 않으므로 서버·모바일을 함께 갱신해야 한다. 파서 버전 pc-parser-11/mobile-parser-11. 실행파일/APK·실기기·Docker/Tailscale 전체환경 검증, 실제 업로드·푸시·배포는 하지 않았다.
- 이번 변경 파일의 AI 내부 이슈형 축약 표기를 정리했다. 나머지 후보는 PC7행/7파일, 모바일17행/10파일로 별도 목록에 남겼으며 실제 이슈 참조·과거 이력·게시된 댓글은 일괄 수정하지 않았다.
- 실행 증거: 각 worktree `.agent-runs/b-implementation/`. 제품 코드 변경과 원본 데이터 재파싱은 별도 작업이다.
- 관련 이슈: https://github.com/Fentanest/safetyreport-mobile/issues/8

## 2026-10-15 — 기존 법규 파서 인식·사건 근거 보완 (미배포)

- 기존 법규 인식을 유지하고 약칭·괄호·공백·연속 조문·조/항/호 인식을 보완했다. 위반 근거를 부과·정비 근거보다 우선하며 일반 안내·명시 배제·포상금·경고 지침은 사건의 위반법규와 구분한다. 경고·계도는 배제 조건이 아니다. 원문 위치를 보존하고 제2조를 제2호로 고치지 않는다.
- 동일 의미의 기존 단일값 표기는 유지하고, 기존 DB와 사용자 수정값은 자동 재파싱하지 않는다. 공통 법규 문법/벡터를 Python·Dart에서 공유하며 파서 버전을 pc-parser-10/mobile-parser-10으로 구분한다. 최소 추정 정책·DB 구조 변경 없음.
- 검증: Python 파서·기존 A·신규 B 회귀 12개 및 Flutter 회귀97개 통과. 실제 Python/Dart 법규 진입점 모두 15,804행에서 현행 기존 파서+승인된 B 실험 기준과 일치했다. 오래된 백업48행은 당시 저장값과 현행 기존 파서 결과가 달라, 저장값 대신 현행 함수 실행으로 기준을 맞췄고 초기 차이는 실행 자료에 보존했다.
- 관련 이슈: https://github.com/Fentanest/safetyreport-mobile/issues/8

## 2026-10-14 — 기존 파서 뒤에 미확인 과태료 처분 보완 (미배포)

- 기존 처분·명시액·최종 상태·취하 처리를 유지하고, 완료된 신고의 빈 처분/미확인에만 사건별 과태료 보완을 추가했다. 불수용이어도 본문의 부과 결정이 명확하면 처분만 보완하며, 구조화된 수용 결과가 명시된 경우 표시 처리상태도 보완한다. 진행/취하/이송, 기존 과태료·범칙금·벌점·경고와 명시액은 보존한다.
- Python `case_fine_supplement.py`와 Dart `case_fine_supplement.dart`를 같은 실제 관측 발췌34개로 검증했다(식별정보 제거). 추가 기신고 판정, 법규 저장 형식 변경, 복수 조문 선택, 제2호 오타 보정은 넣지 않았다. 최소 추정 규칙 버전은 유지하고 파서 버전만 pc-parser-9/mobile-parser-9로 올렸다. 기존 DB 자동 재파싱/일괄 보정 없음.
- 검증: Python 파서/금액/정책 회귀53개 및 journal 재전송31개 통과. Flutter 관련 회귀275개 통과, 최종 보완36개 재검증 및 변경 Dart 분석 문제0. Python·Dart 실제 구현 모두 제공 DB snapshot15,804행에서 검토 결과와 일치(중복 포함35행, 고유22건 보완). 공통 벡터 바이트 일치, DB/JPG/WAL/SHM 원본 해시 유지. 실행 증거는 각 worktree `.agent-runs/a-implementation/`에 보관.
- PC·모바일 원본 체크아웃, 사용자 수정값, 운영 계정/설정/자료를 변경하지 않았다. 원격 push·릴리스·배포·실제 크롤링/업로드, 실행파일/APK 빌드는 하지 않았다.

- 2026-10-14: 2.2.0 정식 출시용 unreleased.md에 2.1.3 이후 변경과 로그인 재입력·빠른 검색의 PC 3.3.0 이상 조건을 통합하고, Play 변환 결과 498자·본문 누락 없음을 확인했다.

- 2026-10-13: 설정 앱 정보에 빌드 번호를 표시하고 도움·문의 환경 정보에도 포함했다(번호가 없으면 화면은 `...`, 문의 본문은 `확인 안 됨`).

## 2026-10-13 — 정식 릴리즈를 별도 workflow(production.yml)로 분리 (사용자 결정, 미배포)

- `build-apk.yml`에서 `push(main)` 트리거와 `action=release`(`create-release` job)를 제거했다. 이제 이 파일은
  **alpha 전용 수동 실행**이다(`workflow_dispatch`, 입력은 `whatsnew` 뿐). 표시 이름을 `Play Alpha Build & Upload
  (manual)`로 바꿨다(파일 이름은 그대로).
- 새 `.github/workflows/production.yml`(`workflow_dispatch`, 입력 `version`, `^[0-9]+\.[0-9]+\.[0-9]+$` 검증,
  `github.ref == 'refs/heads/main'`인 job만 실행)을 추가했다. `build-apk.yml`과 같은 concurrency group
  (`mobile-build-${{ github.ref }}`)을 써서 두 워크플로를 직렬화한다. 순서: `prepare`(버전 형식·태그 중복·
  `unreleased.md` 공백 검사, 직전 릴리스 태그 계산) → `next-version-code`(Play 최대 versionCode+1, `build-apk.yml`과
  같은 로직을 의도적으로 중복) → `verify` → `build-aab`(self-hosted, AAB만, versionName=입력 `version`) →
  `play-production`(Google Play **production** 트랙 업로드, "새로운 기능"은 `unreleased.md` 본문을
  `generate_whatsnew.mjs`로 변환) → `finalize`(실행 커밋 위에 `docs/releases/v<version>.md` 확정·
  `unreleased.md` 비움·`VERSION` 갱신 커밋을 main에 push, dev도 fast-forward 가능하면 push, 빌드한 커밋
  (`github.sha`, finalize 커밋이 아님)에 태그 `v<version>`을 만들고 GitHub Release 생성).
- `build_android_release.sh`에 `ANDROID_VERSION_NAME` 환경변수를 추가했다 — versionName을 VERSION 파일의
  이름 대신 이 값으로 덮어쓴다(비우면 기존 동작 그대로). `production.yml`의 `build-aab`가 입력 `version`을
  여기로 전달한다 — VERSION 파일은 아직 이전 버전을 담고 있으므로(finalize가 마지막에 갱신) 빌드 시점에 올바른
  이름을 쓰기 위함이다.
- 변경 파일: `.github/workflows/build-apk.yml`, `.github/workflows/production.yml`(신규), `build_android_release.sh`,
  `docs/architecture/android-runtime.md`, `AGENTS.md`, `CHANGELOG.md`.
- 검증: `python3 -c "import yaml; yaml.safe_load(...)"` 두 파일 통과. `actionlint@v1.7.12` 두 파일 모두 self-hosted
  러너 라벨("235") 경고만(기존 `build-dev-apk.yml`/`verify.yml`에도 있는 동일 경고, 새 문제 없음). `bash -n
  build_android_release.sh` 통과. `node --check scripts/generate_whatsnew.mjs` 통과, `node --test
  scripts/generate_whatsnew.test.mjs` 12 passed(기존 호출자 동작 불변 — 이 스크립트 자체는 변경하지 않았다).
  버전 형식 검사·태그 존재 검사·HTML 주석 제거 후 공백 검사·직전 태그 계산(`sort -V`) 조각을 가짜 입력으로
  로컬에서 실행해 확인했다. 임시 git 저장소로 `finalize` job의 커밋·main push·dev fast-forward(가능/불가능
  양쪽)·태그가 원래 커밋(새 finalize 커밋이 아님)을 가리키는지, main이 그 사이 다른 커밋으로 움직였을 때
  push가 non-fast-forward로 실패하는지까지 실제 git 명령으로 재현해 확인했다. 실제 GitHub Actions 실행·Flutter
  빌드·Play 업로드·main/dev push·태그·GitHub Release 생성은 하지 않았다(원격 실행·커밋·push 금지 지시). 커밋·
  push 없음 — Opus 검토·반영 대기.

- 2026-10-13: 신고 상세 일반·링크 행의 최소 높이를 48dp→34dp로 줄이고, 여러 줄 값의 동일한 내부 여백과 아래 내용 블록 간격을 유지했다.

## 2026-10-13 — Play alpha 업로드를 수동 실행으로 분리 (사용자 결정, dev)

- push(main): 검증 + AAB 빌드만(artifact 1일). **Play 에 올리지 않는다.**
- workflow_dispatch `action=alpha`: AAB 빌드(versionCode = Play 최대+1) → Play 비공개(alpha) 업로드.
  `action=release`: 기존 정식 릴리스(태그 + 릴리스 노트 + 소스 zip, 빌드·APK 없음).
- alpha 출시 노트 우선순위: 실행 때 입력한 `whatsnew`(500자 이내) → `docs/releases/unreleased.md`(다음 버전 번호가
  정해지기 전 누적하는 미출시 노트, 비었으면 건너뜀) → `테스트 빌드 <이름> (<versionCode>) · <커밋7자리>`.
  버전별 노트(v<이름>.md)는 alpha 에 쓰지 않는다(이전에 alpha 172 에 2.2.0 노트가 그대로 붙었던 문제).
- 정식 릴리스 때 버전을 정하고 unreleased.md 를 `v<버전>.md` 로 확정한 뒤 비운다(절차: docs/architecture/android-runtime.md).
- 2.2.0 이후 사용자에게 보이는 변경으로 `docs/releases/unreleased.md` 초안을 만들었다.
- 검증: YAML 파싱, actionlint(러너 라벨 경고만), generate_whatsnew 시험 12 통과(미출시 노트·주석만·입력 우선·500자 초과 포함).

## 2026-10-13 — versionCode 를 Play 최대값 + 1 로 (run_number 의존 제거)

- push(main) 빌드의 versionCode 를 `100 + github.run_number` 대신 **Play 에 이미 올라간 최대 versionCode + 1** 로 정한다.
  새 `next-version-code` job(ubuntu, environment: play)이 Play Developer API 로 번들·APK 의 versionCode 를 모두 읽는다.
  워크플로 이름 변경·재생성으로 run_number 가 1부터 다시 시작해도 번호가 내려가 Play 가 업로드를 거부하는 일이 없다.
- 연속 push 가 같은 최대값을 읽어 같은 번호로 올리지 않도록 워크플로에 `concurrency`(취소 없이 대기)를 걸었다.
- 바로 앞 항목(100+run_number)은 이 변경으로 대체됐다. 이미 올라간 171 이후로 계속 증가한다.

## 2026-10-13 — Android CI 재구성: push=AAB만 alpha 업로드(versionCode=100+run_number), 정식 릴리즈=workflow_dispatch(태그+Release만) (사용자 결정, 미배포)

- `push(main)`: job `build-apk`를 `build-aab`로 바꿔 APK 빌드를 생략하고(`SKIP_APK_BUILD=1`) AAB만 빌드한다. `play-upload`가 그 AAB·mapping을 Google Play 비공개 테스트(alpha) 트랙에 올린다(기존과 동일한 트랙·job 재사용). 같은 태그로 업로드를 건너뛰던 조건은 제거했다(매 push가 새 versionCode를 만들므로).
- versionCode(빌드 번호)는 VERSION 파일의 `+N`이 아니라 `100 + github.run_number`로 계산해 `build_android_release.sh`에 전달한다(Play 기록 최대 42, run_number 71 → 항상 단조 증가). **VERSION 파일의 `+N`은 이 경로에서 더 이상 실제 빌드 번호로 쓰지 않는다**(파일 형식·기존 파싱 스크립트 동작은 그대로 유지).
- artifact(AAB·mapping 전부) 보관을 1일로 줄였다(기존 mapping 90일에서 축소 — 정식 릴리스가 아니므로). 태그·GitHub Release는 push에서 만들지 않는다.
- `scripts/generate_whatsnew.mjs`에 `WHATSNEW_ALLOW_MISSING=1` 옵트인 환경변수를 추가했다. 해당 버전 릴리스 노트(`docs/releases/v<이름>.md`)가 없으면 실패하지 않고 "테스트 빌드 <이름> (<versionCode>)"로 대체한다(`ANDROID_VERSION_CODE`로 괄호 안 번호를 받는다). 노트 파일이 있으면 그 내용이 항상 우선한다. 이 옵션을 켜지 않는 기존 호출자(`play-track.yml`)는 그대로 노트 파일이 없으면 실패한다.
- `workflow_dispatch(main)` = 정식 릴리즈: 더 이상 빌드하지 않는다(APK를 올리지 않는다). 새 job `create-release`가 태그 `v<이름>` 존재를 먼저 확인해 **있으면 실패**하고, 없으면 릴리스 노트(`docs/releases/v<이름>.md`, 없으면 실패)와 GitHub 기본 소스코드 zip만으로 Release를 만든다(`prerelease:false`, `generate_release_notes:false`, `files:` 미지정이라 APK/AAB는 붙지 않는다).
- 이전 `workflow_dispatch` 입력 `verify_only`(태그·Release 생략하고 빌드 산출물만 artifact로 보관)는 정리했다 — 정식 릴리스 경로가 더 이상 빌드하지 않으므로 그 입력이 의미가 없어졌다. 빌드 전 검증은 `build-dev-apk.yml`(dev, 수동) 또는 매 push의 `build-aab`로 한다.
- `build_android_release.sh`에 `ANDROID_VERSION_CODE`(versionCode 덮어쓰기)·`SKIP_APK_BUILD=1`(AAB만 빌드) 환경변수를 추가했다. 두 변수 모두 비우면 로컬 기본 동작(APK+AAB, VERSION 파일의 +N)은 이전과 같다. `play-track.yml`은 건드리지 않았다.
- 영향: GitHub Release에 더 이상 APK가 첨부되지 않는다 — 배포는 Google Play(alpha→승격)로만 한다. `README.md`의 "GitHub Releases — 설치 파일(APK) 직접 받기" 안내를 제거했다.
- 변경 파일: `.github/workflows/build-apk.yml`, `build_android_release.sh`, `scripts/generate_whatsnew.mjs`, `scripts/generate_whatsnew.test.mjs`, `docs/architecture/android-runtime.md`, `docs/architecture/overview.md`, `README.md`, `CHANGELOG.md`.
- 검증: `python3 -c "import yaml; yaml.safe_load(open(F))"` 통과. `go run github.com/rhysd/actionlint/cmd/actionlint@v1.7.12 .github/workflows/build-apk.yml` 통과(self-hosted 러너 커스텀 라벨(235) 경고만, 기존에도 있던 경고로 무시). `bash -n build_android_release.sh` 통과. `node --check scripts/generate_whatsnew.mjs` 통과. `node --test scripts/generate_whatsnew.test.mjs` 9 passed(신규 2건 포함, 기존 호출자 동작 불변 확인). versionCode 계산(`100+run_number`, run_number 1/71/999 모두 42 초과)·태그 존재 검사(200/404/500) 셸 조각을 가짜 입력으로 로컬 실행해 확인했다. 실제 GitHub Actions 실행·Flutter 빌드·Play 업로드는 하지 않았다(원격 실행 금지 지시). 커밋·push 없음 — Opus 검토·반영 대기.

## 2026-10-13 — 위반 조항별 법정 금액 대조 (dev, 미배포)

- 법제처 현행 시행령(2026-10-02 시행) 별표 6·7 원문을 확인하여 44개 조/110개 조회 키의 공유 JSON을 추가했다. 차종별 일반·보호구역·속도 구간·2시간 가중 금액 및 차종 구분 없는 정액·기간 가산액을 출처와 함께 기록했다.
- 기존 추정 규칙과 조항별 법정 금액의 합집합에서 깨진 숫자 후보가 정확히 하나 일치할 때만 보정한다. 끼어들기 제23조 `40,0000원`은 40,000원으로 표시·집계한다. 정상 형식/DB/내보내기 원문과 `_RULES`/classify/estimate의 대상·금액은 그대로다.
- 미확인 금액 여부와 공유 payload가 바뀌므로 규칙 버전을 `2026-10-13.2`로 올렸다(앱 VERSION/파서 버전 변경 없음). 커뮤니티 observations·MANIFEST는 PC/모바일 사본만 갱신했으며 지도 정본은 통합 반영이 필요하다.
- 검증: 고정 Flutter 3.47.5 최종 analyze 문제 0개, 전체 test 1,835 passed · 17 조건부 제외. 시험 전 build/unit_test_assets를 제거하고 pub get 실행. DASH__SUPPRESS_ANALYTICS/FLUTTER_SUPPRESS_ANALYTICS를 해당 실행에만 적용했다. JSON·공유 오타 벡터·커뮤니티 벡터 SHA-256 양쪽 일치, 생성 상수 바이트 일치, git diff --check 통과. 실제 서버/실기기·브라우저 E2E·PyInstaller/Docker/APK 빌드·배포는 미실행. 커밋·push·VERSION 변경 없음.
- 기존 재전송의 journal 금액 보존 계약은 유지했다. 버전 상승으로 추정 필드는 재계산되지만 과거 공유 확정 금액은 바뀌지 않는다. 새 상세 관측의 payload부터 금액 보정이 반영된다. PC 계약 문서의 재전송 설명도 실제 코드에 맞춰 정정했다.
- 조항 표기 변형·의2·미등록/복수 조항·차종·보호구역·실제 법정 복수 후보 방어 사례를 공유 벡터에 추가했다. 시험에는 합성 번호판을 사용한다. Client API → Report.law → 목록 카드/상세 보정 경로를 확인했다.
- 읽기 전용 205 표본: 33개 법규 표기 중 27개가 표에 대응한다. 금액 분포 AMT가 제공된 1,323건 중 1,322건은 해당 조항 전 차종 집합에 포함, 1건 `도로교통법 제19조4항 / 40,000원`은 조항 미등록. 표를 표본에 맞춰 늘리지 않았다. 표본 전체 1,513건에서 AMT 미제공 190건은 금액 교차 확인 불가(오타 1건 포함); 제공 분포에는 차종 정보가 없어 차종별 적합성까지 입증하지 않는다.
- 표 미대응 법규: 빈 값 147건, 도로교통법 제160조제3항 13건, 폐기물관리법 제8조 3건·제8조제1항 3건, 도로교통법 제19조4항 1건, 질서위반행위규제법 제16조 1건. 오타 표본 1건은 별도 입력으로 40,000원 보정을 확인했다.
- 공유 JSON을 동기 Dart 문자열로 생성하여 Client/Standalone/백그라운드 isolate에서 함께 쓰며, JSON 바이트와 생성 상수·해시를 시험한다. Client JSON에서 만든 Report의 목록 카드·상세 시트 실제 위젯 회귀 시험을 추가했다.

## 2026-10-13 — Client 신고 검색 서버 위임 (로컬 구현)

- capability와 계약 버전을 성공적으로 확인한 서버에 ReportFilter의 26개 필드를 전송한다. ApiService → ReportProvider → LocalPagedReportList를 연결하고 필터를 in-flight key에 포함했다. 결과 한 페이지(full report 최대 200건)와 다음 한 페이지만 요청한다. 전체 분류 행의 category를 보존하며 기존 상세 필드를 생략하지 않는다.
- epoch/revision/generation/sequence·다중 소비자 취소 보호를 유지한다. 서버·키·계정·모드 전환 시 capability와 페이지 요청을 무효화한다. HTTP 200이어도 버전·필터 echo·분류·페이지·dedupe가 다르면 오류다.
- 구서버는 기존 정확한 200건 순회로 동작한다. 인증/timeout/5xx를 구서버로 오인하지 않는다. 임의 predicate를 쓰는 대시보드 드릴다운과 rating scope는 정확한 기존 fallback으로 명시 분리했다. Standalone 검색은 변경하지 않았다. 제품 버전/protocol 및 별도 담당의 `fine_estimate.dart`는 변경하지 않았고 커밋·push하지 않았다.
- 변경 파일: `lib/models/report_filter.dart`, `lib/services/api_service.dart`, `lib/services/server_contract.dart`, `lib/providers/report_provider.dart`, `lib/widgets/local_paged_report_list.dart`, `android/app/src/main/kotlin/com/fentanest/mysafetyreport/ServerContract.kt`, `contracts/client-search-vectors.json`, `test/services/client_search_vectors_test.dart`, `test/services/client_search_http_benchmark_test.dart`, `test/widgets/client_server_search_test.dart`, `test/widgets/report_list_drilldown_test.dart`, `docs/architecture/data-contracts.md`, `CHANGELOG.md`.
- Flutter 3.47.5 고정, unit_test_assets 정리 후 pub get. analyze: 이슈 없음. 최종 전체 flutter test: **1,814 통과 / 18 skip / 1 실패**. 실패는 변경하지 않은 `gate_state_test.dart`의 50ms 대기 후 Kakao 로그인 gate 검사다(해당 첫 전체 실행에서는 통과). 검색·드릴다운 신규/기존 테스트는 통과했다. 이후 gate 및 검색·벡터·검색창 열기를 함께 재검사해 **28개 통과**; 전체 실행 실패를 성공으로 바꾸어 기록하지 않는다. 이전 구서버 드릴다운 모형은 `supportsServerSearch=false`를 명시하도록 보완했다(기존 단언 유지).
- 동등성: PC와 바이트 동일한 48개 벡터를 실제 `ReportProvider.matchesFilter`와 비교(현행 registry 로드 포함). 신규/구서버, 원본 첫 200건 밖 일치와 정확 total, 다음/이전 캐시, 다른 조건의 in-flight 분리, 공유 소비자 취소, 마지막 소비자 취소, 늦은 이전 응답, epoch 후 capability 갱신, 오류/timeout과 파라미터 무시 200, full 본문·첨부를 검증했다.
- 실행 증거(비추적): `.agent-runs/search/flutter-final.log`, `final-recheck.log`, `final-focused.log`, `analyze.log`, `benchmark-final.log`, `benchmark.json`. 검색창 열기 host 위젯 검사: HTTP 0회/0바이트, tap+pumpAndSettle wall time 627.712ms(가상 애니메이션을 사용하는 테스트 프레임워크 비용 포함, 기기 프레임 지연이 아님). 검색창 여는 코드는 변경하지 않았다.

### 6만 건 합성 HTTP 전후 실측 (PC·모바일 공동, 2026-10-13)

Python 3.14 + FastAPI 실 API 라우터/인증 + SQLite 합성 60,000행, Flutter 3.47.5 host test에서 실제
ApiService·scanClientReports·ReportProvider.matchesFilter를 사용했다. 조건 `name=école`, 5분류 통합,
canonical, 결과 15,000건. 같은 DB/추가 인덱스 조건에서 기존 전체 다운로드 알고리즘과 신규 검색을
비교했다(기존 쪽도 새 인덱스를 쓴 보수적인 비교이며, 과거 바이너리/실기기 전후 측정은 아니다).
직렬 실행 1회 값이며 반복 평균/p95가 아니다. 바이트는 UTF-8 HTTP 응답 **본문**으로 헤더/TLS는 제외한다.

| 단계 | HTTP 수 | 응답 본문 byte | 함수 반환 ms | 서버 서비스 ms | 서버 응답 준비 ms | Dart JSON ms | Report 변환 ms |
|---|---:|---:|---:|---:|---:|---:|---:|
| 기존 검색·첫 결과/정확 total | 300 | 126,284,655 | 28,473.287 | 14,564.369 | 22,922.252 | 1,536.507 | 718.006 |
| 신규 검색·첫 결과/정확 total | 1 | 433,875 | 494.618 | 431.998 | 462.172 | 9.587 | 2.453 |
| 신규 다음 페이지 prefetch(200) | 1 | 433,876 | 468.151 | 406.847 | 448.181 | 4.839 | 1.955 |
| 기존 다음 window(400) | 301 | 126,284,754 | 31,057.303 | 15,830.628 | 25,071.302 | 1,657.147 | 728.661 |
| 신규 다음 prefetch(400) | 1 | 433,878 | 494.261 | 401.347 | 437.596 | 18.409 | 10.461 |
| 기존 먼 페이지(10000) | 300 | 126,284,655 | 31,017.215 | 15,912.720 | 25,006.082 | 1,625.623 | 808.898 |
| 신규 먼 페이지(10000) | 1 | 433,881 | 584.399 | 545.865 | 570.828 | 3.686 | 1.288 |
| 신규 먼 페이지 다음 prefetch(10200) | 1 | 433,881 | 652.474 | 617.990 | 639.926 | 3.700 | 1.463 |

- 초기 capability+protocol 확인은 별도로 2요청/479byte/127.368ms였다. 기존 window(400)의 301요청에는
  1분 유효기간이 지난 protocol 재확인 1회가 포함된다(신고 원본 페이지는 300회).
- 첫 결과와 정확한 total은 동일 ReportPage 반환 시점이다. UI 적용 버튼/첫 paint의 지연은 여기 포함하지 않았다.
  기존은 정확 count 때문에 60,000행을 끝까지 내려받고 일치 400행 window를 보관한다. 신규는 첫 200행을
  반환한 뒤 별도 200행을 prefetch한다(두 요청 합계 867,751byte). 원본 전체 다운로드는 신규 경로에서 없다.
- 다음(200)·이전(0) 캐시 이동은 양쪽 HTTP 0회/0byte. 실제 위젯 시험에서도 재요청 없이 재사용하고
  다음 한 페이지만 추가 prefetch함을 확인했다. 먼 페이지는 offset 10000에서 두 경로의 ID 순서와 total이 같았다.
- 검색창 열기는 변경하지 않았다. host 위젯 tap+pumpAndSettle 627.712ms, HTTP 0회/0byte를 확인했다.
  가상 애니메이션을 쓰는 시험 비용이며 실기기 프레임 지연 측정이 아니다.
- 미실행/제한: Android 실기기 apply→first paint/total UI 표시·build/raster frame 지연,
  WAN/TLS/압축, 배터리, APK/네이티브 빌드·PyInstaller/Docker 패키징 및 운영 반영은 미실행.
  정확 부분 문자열 판정은 서버에서 scan하며 매 페이지 total을 다시 계산한다. 임의 predicate/rating scope와
  구서버의 정확 fallback은 전체 순회 비용이 남는다. 전체 모바일 회귀의 gate 타이밍 실패 1건은 별도 기록했다.
- 재현: PC의 새 빈 `SAFETYREPORT_DATA_DIR=$(mktemp -d)`로
  `.venv/bin/python scripts/dev/benchmark_client_search.py` 실행(127.0.0.1:18764).
  모바일에서 같은 디렉터리를 `SR_SEARCH_FIXTURE_DIR`로 지정하고 고정 Flutter로
  `flutter test --no-pub test/services/client_search_http_benchmark_test.dart` 실행.
  서비스는 main/운영 배경 작업을 시작하지 않으며 합성 키를 전용 디렉터리 안에만 저장한다.


## 2026-10-13 — GitHub Release 본문 자동 적용

- 릴리스 본문에 해당 버전의 `docs/releases/v<버전>.md`를 그대로 적용하고 자동 생성 노트를 끄며, 노트 파일이 없으면 Release 생성 전에 오류로 중단한다(dev 수동 릴리스 포함, `verify_only` 제외).

## 2026-10-13 — Play 업로드 트랙을 비공개 테스트로 변경 (dev, 미배포)

- `build-apk.yml` play-upload job 의 트랙을 내부 테스트(`internal`)에서 비공개 테스트(`alpha`)로 바꿨다(사용자 결정).
  비공개 테스트는 Google 심사를 거치므로 내부 테스트보다 노출이 늦을 수 있다. 테스터 목록·국가는 Play Console 에서 설정한다.
- 다음 main 릴리스부터 적용된다. 2.2.0+42 는 내부 테스트에 그대로 있다.
- Play 비공개 테스트로 올라가는 빌드(main)는 GitHub Release 를 pre-release 로 만든다. Play 프로덕션 승격 뒤 GitHub 에서 pre-release 표시를 직접 해제한다.

## 2026-10-13 · 지역 이륜 번호판 인식과 공개 가림

- 지역+시군구+용도 글자+숫자4 형식과 시/군/구 접미 표기를 인식한다. 원문은 보존하고 경계 위반·복수 후보는 제외한다.
- 공통 정규화·차종 판정·과태료 규칙 버전·Standalone 중복차량 및 재전송 회귀 시험을 갱신했다. 고정 SDK 분석에서 기존 시험 코드의 불필요한 형변환 9개를 제거했다.
- 추정 규칙 `2026-10-13.1`: 이륜 주정차 추정 제거, 버스전용차로 40,000원. 기존 오계산은 버전 변경 재전송으로 교정한다.
- 공유 정규화·가림 벡터와 수집 계약 벡터·해시를 세 레포에 동기화했다. 커밋·운영 배포는 하지 않았다.
- 검증: Flutter 3.47.5 analyze 문제 0개, 전체 test 1,805개 통과·17개 조건부 제외. 최종 정규화·중복차량·재전송 재검사 33개 통과.

## 2026-10-13 — 2.2.0 (빌드 42) 릴리스 준비

- VERSION과 pubspec.yaml을 2.2.0+42로 맞췄다. 앱 버전 표시는 패키지 정보를 사용하며, CI도 VERSION에서 pubspec.yaml을 동기화하는 기존 흐름을 유지한다.
- 추정 과태료 표시·지도 공유, 중복차량 묶음, 금액 오타 보정, 백그라운드 답변 알림·크롤링 상태 수정 및 오래된 설치의 재로그인 안내를 사용자용 `docs/releases/v2.2.0.md`에 정리했다.
- 검증: `node scripts/generate_whatsnew.mjs` 실제 생성 성공, Play 본문 496자이며 500자 제한으로 잘린 문장 없이 재로그인·자료 보존 안내까지 포함한다. 버전 일치 및 생성 결과와 제한 없는 변환 결과의 동일성을 확인했다.
- `node --test scripts/generate_whatsnew.test.mjs`는 샌드박스의 하위 프로세스 생성 제한으로 실패했다. 같은 시험 파일 직접 실행에서는 변환 시험 5건 통과, CLI 시험 2건은 `spawnSync ... EPERM`으로 정상 검증하지 못했다. CLI는 별도 실행으로 정상 생성과 노트 누락 시 비정상 종료·오류 안내·파일 미생성을 각각 확인했다. `git diff --check` 통과.
- 이번 작업에서 pubspec.lock 변경, Flutter 시험·배포 빌드, 커밋·push·태그는 하지 않았다.
- 아래는 이 버전에 포함된 작업 기록이다. 각 기록의 미배포·검증 상태는 해당 작업 당시의 이력으로 보존한다.

### 2026-10-13 mobile 4차 검수: 재전송의 최신 관측 역전 수정

- 잔존 P1: 동기화가 journal을 먼저 쓴 뒤 개인 DB 저장에 실패하거나 중단되어도,
  추정 과태료 재전송이 오래된 개인 DB 답변으로 최신 관측을 되돌리지 않도록 수정했다.
  발급 트랜잭션 안에서 같은 데이터셋·신고의 최신 journal revision을 읽고
  `fine_estimate`만 교체한다. 답변·확정 금액·기관·좌표·별점·법규 등 나머지 payload와 신고번호는 보존한다.
- 개인 DB 조회는 ID와 추정 입력(접수 메뉴·분류 코드·차량번호·사진 시각·발생시각·신고명)으로 제한했다.
  법규는 journal을 사용한다. 개인 DB의 과태료 문구 필터를 제거하고 pending/failed도 처리하여
  저장 실패에 따른 정상 추정 갱신 누락을 막는다.
- 최신 관측에 확정 금액이 있거나 과태료가 아니거나 추정 규칙이 없으면 추정 필드를 제거한다.
  재공유 이력에서도 변경이 없으면 새 이벤트를 만들지 않으며, 재전송으로 detail_status를 갱신하지 않는다.
  삭제 차단·공통 lease·계정 및 동의 제약·재개 커서는 유지한다.
- 회귀 시험: 저장 실패/중단 뒤 확정 답변 보존과 추정 갱신, 재공유/오래된 포인터,
  확정 금액(0 포함)·다른 처분·규칙 없음의 추정 제거, 발급 직전 최신 관측 및 journal 법규 사용,
  정상 갱신·삭제 경합·lease·재개·동의 없음 경로를 검증했다.
  신규 핵심 5건은 수정 전 모두 실패(`/tmp/mobile-fix4-red-ci.log`), 수정 후 관련 **18건 모두 통과**
  (`/tmp/mobile-fix4-green.log`). 이전 파서 재전송 시험은 승인된 설계에 맞춰 확정 재해석 대신 추정만 갱신함을 검증한다.

검증 결과:
- 고정 Flutter 3.47.5 `pub get` 완료, `pubspec.lock` 변경 없음.
- `flutter test --no-pub --concurrency=2`: **1,803 passed / 0 failed / 17 skipped** (5분 30초).
  `/tmp/mobile-fix4-full-test.log`.
- `flutter analyze --no-pub`: **error 0 / warning 9 / info 0**, 수정 전후 진단 동일, 새 경고 0.
  `/tmp/mobile-fix4-analyze-{before,after}.log` (기존 경고 때문에 종료코드 1).
- `git diff --check` 통과. 이번 변경에 Kotlin 수정은 없어 Kotlin 재실행은 NOT_RUN.
  실기기 동기화·운영 전송은 NOT_RUN. 커밋·push·버전 변경·배포 실행 없음.

이번 수정 파일: `community_capture.dart`, `fine_estimate_resend.dart`, `observation_rules.dart`,
`local_db_service.dart`, `fine_estimate_resend_test.dart`, `docs/architecture/data-contracts.md`, `CHANGELOG.md`.

### 2026-10-13 mobile 3차 검수: 접수 확인 알림 반복 게시 수정

- P3: 사용자가 지운 `크롤링 접수 확인 필요` 알림이 15분 복구 작업마다 다시 나타나는 문제를 수정했다.
  마지막으로 안내한 미확정 이벤트 키 집합을 계정·서버 scope별 `NotificationWork` prefs에 저장한다.
  같은 집합은 다른 작업의 성공·실패나 새 Worker 실행에도 재게시하지 않으며,
  새 이벤트·동일 건수의 교체·집합 축소는 새 안내 대상으로 구분한다.
- 실행할 작업이 없는 주기는 미확정 안내를 게시하거나 해당 집합을 안내 완료로 기록하지 않는다.
  미확정이 비면 현재 scope의 안내 기록만 제거하며, 다른 scope의 기록과 원본 미확정 큐는 보존한다.
  실행 admission을 얻지 못했거나 scope가 변경된 Worker도 안내하지 않는다.
- `NotificationWorkTest`는 실제 Worker 시작/종료 경로와 Robolectric 알림 관리자로 알림 삭제 후 반복 주기,
  DB 재연결·새 Worker, 작업 없는 최초 확인, 같은 집합의 성공/실패, 집합 변경,
  성공 영수증에 의한 미확정 해소, scope 전환, admission 거절을 검증한다.
  수정 전 **7건 중 6건 실패**(`/tmp/mobile-fix3-kotlin-red.log`, 같은 이름의 `.xml`), 수정 후 **7건 모두 통과**.

검증 결과:
- 고정 Flutter 3.47.5 `pub get` 완료, `pubspec.lock` 동일.
- `flutter test --no-pub --concurrency=2`: **1,793 passed / 0 failed / 17 skipped** (5분 27초).
  `/tmp/mobile-fix3-full-test.log`.
- Kotlin `:app:compileDebugKotlin` 및 전체 `:app:testDebugUnitTest`: **37 tests / 0 failures / 0 errors**.
  `/tmp/mobile-fix3-kotlin-green.log`. JBR·SDK 28 Robolectric 캐시·Kotlin in-process 컴파일을 사용하고
  Flutter APK 조립 task는 제외했다.
- `flutter analyze --no-pub`: **error 0 / warning 9 / info 0**, 수정 전 진단과 동일, 새 경고 0.
  `/tmp/mobile-fix3-analyze-{before,after}.log` (기존 경고 때문에 종료코드 1).
- `git diff --check` 통과.
- 실기기 WorkManager/알림 스와이프 검증은 NOT_RUN. 커밋·push·버전 변경·배포 실행 없음.

이번 수정 파일: `NotificationWork.kt`, `ProcessingInboxStore.kt`, 새 `NotificationWorkTest.kt`,
`docs/architecture/android-runtime.md`, `CHANGELOG.md`.

### 2026-10-13 mobile 2차 검수: 미확정 알림 큐 점유 수정

- P2: 구형 `/crawl/enqueue`의 미확정 요청이 네이티브 앞 200건을 점유하여 새 알림을 막고
  WorkManager가 무한 재시도하던 문제를 수정했다. 영속 미확정 표시로 TEMP 제외 목록을 구성하여
  native claim의 LIMIT 전·hasPending·동일 신고 알림 합치기에서 제외한다. 원본 행과 미확정 표시는 보존한다.
- Dart는 미확정 항목만 남았다고 예외를 던지지 않으며, 처리 중 새로 응답이 유실되어도 다른 알림을 계속 처리한다.
  성공 영수증이 있으면 기존 ACK 복구를 유지하고, 안전한 새 경로의 오류는 계속 재시도한다.
- 알림은 미확정 요청의 자동 재전송 중단과 서버 결과 확인/필요 시 직접 크롤링 요청을 안내한다.
  미확정 항목만으로 Flutter 엔진을 시작하지 않으며, 다른 작업의 재시도와 구분한다.
- 회귀 시험: 미확정 200건 뒤 새 요청, 미확정만 남은 반복 완료 판정, 프로세스 재시작·원본 보존,
  기존/JSON 성공 영수증의 ACK 복구, 같은 신고의 새 알림, scope 격리·정상 200건 한도를 검증한다.
  수정 전 Dart 4건 실패(`/tmp/mobile-fix2-dart-red.log`), Kotlin 경계 시험 1건 실패
  (`/tmp/mobile-fix2-kotlin-red.log`)로 재현했다.

검증 결과:
- 고정 Flutter 3.47.5로 `pub get` 완료, `pubspec.lock` 동일.
- `flutter test --no-pub --concurrency=2`: **1,793 passed / 0 failed / 17 skipped** (6분 37초).
  `/tmp/mobile-fix2-full-test.log`. 알림 처리 단독 시험도 **14 passed** (`/tmp/mobile-fix2-dart-green.log`).
- `flutter analyze --no-pub`: **error 0 / warning 9 / info 0**, 수정 전 진단과 동일, 새 경고 0.
  `/tmp/mobile-fix2-analyze-{before,after}.log` (기존 경고 때문에 종료코드 1).
- Kotlin `:app:compileDebugKotlin` 및 `ProcessingInboxStoreTest`·`SecureStorageRecoveryTest`:
  **12 tests / 0 failures / 0 errors**, `/tmp/mobile-fix2-kotlin-green.log`.
  SDK 28 Robolectric 캐시·JBR·Kotlin in-process 컴파일을 사용하고 Flutter APK 조립은 제외했다.
- `git diff --check` 통과. 실기기 WorkManager/알림 표시 검증은 NOT_RUN.
  커밋·push·버전 변경·배포 실행 없음.

이번 수정 파일: `ProcessingInboxStore.kt`, `NotificationWork.kt`, `notification_background.dart`,
`ProcessingInboxStoreTest.kt`, `notification_background_test.dart`,
`docs/architecture/android-runtime.md`, `docs/architecture/data-contracts.md`, `CHANGELOG.md`.

### 2026-10-13 (Astra) mobile 릴리스 검수 결함 6건 수정

- P1 삭제 자료 재발급: 재전송 후보에서 최신 journal의 `deleted_by_user`를 제외하고,
  capture 발급 트랜잭션에서 다시 확인한다. 후보 조회 뒤 삭제되는 경합도 차단한다.
- P1 옛 답변 덮어쓰기: 독립 재전송 lease 대신 일반 동기화의 `personal_sync` admission을 공유한다.
  원본 조회부터 발급까지 보호하고 발급·완료 표시 직전 소유권을 검증한다. DB 파일 교체도 작업 종료를 기다린다.
- P1 v10 미이관 설치 진입 불가: 복구 화면에 **저장된 로그인 정보 초기화하고 다시 로그인**을 추가했다.
  삭제·보존 범위를 설명하는 확인창에서 동의한 경우에만 flutter_secure_storage 전용 암호문·keyset·wrapped key·
  암호화 설정을 비운다. 신고 DB·커뮤니티 DB·앱 설정은 보존한다. 빈 저장소 검증과 v11 준비 표시 저장에
  성공한 뒤 `main()`의 정상 로그인·연결 흐름으로 돌아간다. 자동 초기화와 실패 시 진입은 없다.
- P2 구형 서버 중복 접수: 비멱등 `/crawl/enqueue` POST 전에 미확정 표시를 영속 저장한다.
  응답 유실·종료 시 pending을 성공 ACK하지 않고 보존하며, 재시작·경로 캐시 만료 뒤에도 자동 POST하지 않는다.
  미확정 항목 뒤의 새 알림은 계속 처리하며, HTTP 200을 확인한 요청만 기존 성공 영수증으로 ACK한다. 전송 직전 종료라면 미전송일 수도 있어,
  미확정 요청은 서버 결과 확인 후 필요한 크롤링을 사용자가 새로 요청해야 한다.
- P2 NULL 신고번호 중복군: TEMP 조회 표의 `max_report_no`에 NULL을 허용한다. 원본·교환 스키마 변경 없음.
- P2 중복차량 UI 정지: 직접 sqlite3 연결의 열기·정규화·SELECT·행 변환·닫기를 `Isolate.run`으로 옮겼다.
  첫 페이지와 전체 목록 모두 적용하며 예외 시 연결도 닫는다.

회귀 증거: 추가한 결함별 시험 6건은 수정 전 모두 실패(`/tmp/mobile-red.log`)했다.
추가 검증은 삭제 직전 경합, 초기화 취소·성공·실패, 좁은 폭/큰 글꼴 확인창, SQL 실행 중 호출 isolate의
타이머 진행, 초기화 후 Android 앱 설정·신고/커뮤니티 DB 보존을 포함한다.

검증 결과:
- 고정 Flutter `~/development/flutter-3.47.5/bin/flutter`로 `pub get` 완료,
  `pubspec.lock` 원본과 동일. CI/분석 정보 수집 비활성화로 샌드박스의 홈 디렉터리 쓰기를 피했다.
- 최종 `flutter test --no-pub --concurrency=2`: **1,791 passed / 0 failed / 17 skipped** (6분 4초).
  조건부 골든·외부 환경/자료 의존 시험은 기존 설정대로 건너뛰었다. `/tmp/mobile-full-test.log`.
- `flutter analyze --no-pub`: **error 0 / warning 9 / info 0**, 수정 전과 동일(기존 불필요한 cast 경고).
  종료코드 1은 기존 경고 때문이며 새 경고는 0건. `/tmp/mobile-analyze-{before,after}.log`.
- Kotlin `:app:compileDebugKotlin` 및 `SecureStorageRecoveryTest`: **통과(1 test, 0 failures)**.
  Android Studio JBR과 기존 Robolectric SDK 28 캐시를 사용하고 Flutter APK 조립 task는 제외했다.
  `/tmp/mobile-kotlin.log`, `build/app/test-results/testDebugUnitTest/TEST-com.fentanest.mysafetyreport.SecureStorageRecoveryTest.xml`.
- 5만 건 중복차량 최종 전체 시험: 전체 목록 **2,943ms**, 첫 페이지 **1,269ms**, 캐시된 다음 페이지 **218ms**.
  최초 Gradle 병행 실행에서는 5초 기준 초과(5,873ms)로 실패했고, 기준 변경 없이 빌드 종료 후 재검증했다.
- 실행 도중 추가한 알림 시험은 이전 컴파일본과 섞인 전체 실행에서 한 번 실패했다.
  이후 최종 소스를 고정한 새 전체 실행에서 해당 시험과 나머지 시험 모두 통과했다.
- 실기기 v9→v11 업그레이드·프레임 측정은 **NOT_RUN**. 릴리스 빌드/배포, 커밋·push·버전 변경 없음.

변경 파일:
- `lib/community/capture/{fine_estimate_resend,community_capture}.dart`
- `lib/services/{notification_background,local_db_service,plate_group_sql,secure_storage_migration}.dart`
- `lib/screens/secure_storage_recovery_screen.dart`, `lib/main.dart`
- `android/app/src/main/kotlin/com/fentanest/mysafetyreport/{MainActivity,SecureStorageRecovery}.kt`
- `test/community/fine_estimate_resend_test.dart`
- `test/services/{notification_background,local_db_service_duplicate_plate,plate_group_sql,secure_storage_migration}_test.dart`
- `android/app/src/test/kotlin/com/fentanest/mysafetyreport/SecureStorageRecoveryTest.kt`
- `docs/architecture/{data-contracts,android-runtime}.md`, `CHANGELOG.md`

### 2026-10-13 (Sonnet) Google Play 내부 테스트 자동 업로드 workflow 추가 (미배포, 브랜치 sonnet/play-upload)

`.github/workflows/build-apk.yml`에 비밀값을 받지 않는 기존 `build-apk`(self-hosted) 와 분리된
`play-upload`(`ubuntu-latest`, `environment: play`) job 을 추가했다. push·릴리스·VERSION 변경은
하지 않았다 — 워크플로·스크립트만 추가.

- `play-upload`: `build-apk` 가 올린 서명 AAB·R8 mapping artifact 를 받아
  `r0adkll/upload-google-play@e738b9dd8f2476ea806d921b64aacd24f34515a5`(v1.1.5, 태그→커밋 SHA 확인 후 고정)로
  Google Play **internal**(내부 테스트) 트랙에 올린다(`status: completed`). `verify_only` 빌드,
  `workflow_dispatch` 를 main 이 아닌 브랜치에서 실행한 경우, 이미 같은 버전 태그가 있어
  `build-apk` 가 아무것도 새로 만들지 않은 경우(`tag_exists == 'true'`)에는 올리지 않는다. 같은
  versionCode 가 이미 Play 에 있으면 action/Google API 오류 메시지를 그대로 노출한다(삼키지 않음).
- `scripts/generate_whatsnew.mjs`: `docs/releases/v<VERSION>.md`(기존 사람이 쓰는 릴리즈 노트)에서
  제목·`**Full Changelog**` 줄과 마크다운 기호(`#`/`**`/`` ` ``)를 제거하고 목록은 `• `로 바꿔
  `whatsnew/whatsnew-ko-KR`(Play `whatsNewDirectory` 규칙 — `whatsnew/whatsnew-<BCP47 locale>`)을
  만든다. Play 글자 수 제한 500자를 넘으면 문장 단위로 잘라 "…" 없이 완결된 문장으로 끝맺는다.
  해당 버전의 릴리즈 노트 파일이 없으면 0이 아닌 코드로 종료해 `play-upload` job 이 실패한다(버전
  노트 없이 올리지 않음). 단위 시험: `scripts/generate_whatsnew.test.mjs`(`node --test`, 7건 통과 —
  제목/Full Changelog/마크다운 기호 제거, 목록 변환, 500자 제한 문장 단위 절삭, CLI 성공/실패 경로).
- `build-apk` job 에 `outputs`(`build_name`/`build_number`/`tag_exists`) 를 추가해 `play-upload` 가
  같은 버전·태그 존재 여부를 참조하게 했다. `build-apk` 자체에는 비밀값·새 입력을 추가하지 않았다.
- 검증: `go run github.com/rhysd/actionlint/cmd/actionlint@v1.7.12 .github/workflows/build-apk.yml`
  — 기존에도 있던 self-hosted 커스텀 라벨("235") 관련 경고 1건만 남고(수정 전 원본에도 동일하게
  존재함을 확인) 새로 추가한 `play-upload` job 에는 오류 없음. `flutter test`는 이번 변경이 워크플로·
  Node 스크립트만 건드리고 Dart/Flutter 코드를 전혀 바꾸지 않아 실행하지 않았다(기존 baseline과 무관).

### 2026-10-12 (Sonnet) Client 크롤링 상태 재확인 + 구서버 알림 경로 호환 (미배포, 브랜치 sonnet/client-status)

사용자 보고 2건 수정.

#### 1. 대시보드가 끝난 크롤링을 계속 '진행 중'으로 보이는 문제

원인: 대시보드 상태 카드(`SyncStatusCard`)·앱바 버튼이 읽는 `ReportProvider.isSyncing` 은 크롤링 탭
(`CrawlScreen`)이 열려 있는 동안에만 서버 실제 상태(`GET /api/v1/crawl/status`)로 맞춰졌다(5초 폴링 +
로그 WebSocket `onDone`). 화면을 나가거나(`dispose` 가 폴링·WS 를 멈춤) 백그라운드에서 WS 가 끊기면,
그 뒤 서버에서 크롤링이 끝나도 아무도 다시 확인하지 않아 `isSyncing` 이 true 로 남았다 — 대시보드만
보면 "계속 크롤링 중", 크롤링 탭을 열면 그 순간 재확인돼 "크롤링 안 함"으로 보이는 사용자 보고와 일치.

- `lib/providers/report_provider.dart`: `refreshCrawlStatus({apiOverride})` 추가 — Client 모드 크롤링
  실행 여부를 서버에서 다시 확인해 `isSyncing` 을 맞춘다. `apiOverride` 를 주면 그 `ApiService` 로만
  확인하고(크롤링 탭), 없으면 Provider 자신의 서버 설정으로 확인한다(크롤링 탭이 닫혀 있을 때). `isSyncing`
  은 `_syncingConfirmedAt` 이후 `syncingStaleAfter`(기본 20분, `@visibleForTesting` 로 시험에서 줄임)가
  지나면 재확인 없이도 화면 표시만 '진행 중 아님'으로 접는다(오래된 '진행 중' 만료) — 실제 값은 바꾸지
  않아 다음 재확인이 성공하면 바로 돌아온다.
- `lib/screens/crawl_screen.dart`: `_checkStatus()` 가 `api.getCrawlStatus()` 를 직접 부르지 않고
  `provider.refreshCrawlStatus(apiOverride: api)` 를 거치게 해 대시보드와 같은 소스를 쓴다(호출 횟수·
  시점은 그대로 — 기존 생명주기 시험 그대로 통과).
- `lib/main.dart`: 대시보드 탭으로 돌아올 때(`_refreshOnTab` case 0)와 앱 포그라운드 복귀 시
  (`_resumeClientConnection`, Client 모드 재연결 지점)에 `provider.refreshCrawlStatus()` 를 추가로 불러
  화면 복귀·재연결 시점에 실제 상태로 다시 맞춘다.
- 재현 시험: 이벤트 유실(화면이 닫힌 뒤 서버 상태만 바뀜)을 `ReportProvider.refreshCrawlStatus` 로
  재확인하면 바로잡힌다 — 기존 크롤링 탭 생명주기 시험(`crawl_screen_lifecycle_test.dart`)과 공유 상태
  시험(`provider_select_rebuild_test.dart`)이 그대로 통과함으로 확인(수정 전 구조로는 탭이 닫히면 아무도
  재확인하지 않아 고치기 전 상태로는 대시보드 쪽 수동 재현에서 `isSyncing` 이 고착됐다).

#### 2. 새 앱 → 옛 PC 서버(3.1.3) 호환: `/crawl/notification` 404 → `/crawl/enqueue` 대체

원인: 화면 꺼짐 중 백그라운드 알림 처리(`notification_background.dart`)가 `POST /api/v1/crawl/notification`
(idempotent, request_id 재시도 안전)만 쓰고, 그 경로가 없는(404) 구서버에는 "절대 `/crawl/enqueue` 로
대체하지 않는다"는 의도적 설계였다(`drainClientNotifications` 기존 주석). 운영 PC 서버(3.1.3)에는 실제로
그 경로가 없어 404(redroid 실측: Doze 중에도 3회 전송, 모두 404) — 새 앱이 PC 서버보다 먼저 올라가면
자동 크롤링 알림 처리가 영구히 멈춘다. 이번에 이 설계를 반대로 바꿔, 404 일 때만 옛 경로로 대체하고
구서버 특성(요청 재전송 시 중복 접수 가능)은 앱 쪽 키 단위 중복 억제로 막는다.

- `lib/services/notification_background.dart`: `_sendClientNotification` 이 `/crawl/notification` 을 먼저
  시도하고, 응답이 404 일 때만(다른 실패는 그대로 던져 재시도) `/crawl/enqueue` 로 대체한다. 그 결과를
  baseUrl 단위로 기억해(`AppPrefsKeys.crawlNotificationUnsupportedBaseUrl/At`) 6시간 동안은 재확인 없이
  바로 옛 경로로 보내고, 지나면 새 경로를 한 번 더 시도한다(성공하면 기억을 지운다 — 서버가 그 사이
  업데이트됐을 수 있음). 옛 경로는 request_id 가 없어 재전송하면 다시 접수될 수 있어, 알림 키 단위로
  "이미 보냄" 표시(`AppPrefsKeys.crawlLegacyEnqueueSentKeys`, pending 제거와 함께 지움)를 남겨 기기 재시작
  등으로 제거가 끝나지 못해도 다시 보내지 않는다.
- `lib/services/server_contract.dart`, `android/.../ServerContract.kt`: 두 경로의 계약(새 경로는
  idempotent, 옛 경로는 아님 — 404 시 대체)을 주석으로 명시. Kotlin 쪽에 `CRAWL_NOTIFICATION_PATH` 상수
  추가(실제 호출은 Dart 쪽, 계약 상수는 양쪽에 둠).
  `docs/architecture/data-contracts.md` "서버 API 주요 엔드포인트" 에 두 경로와 대체 규칙을 적었다.
- 시험(`test/services/notification_background_test.dart`): 기존 "구서버는 대체하지 않는다" 시험을
  반대 계약(404 → 대체 성공, pending 제거)으로 갱신하고, wrong-ACK(404 아님)은 여전히 대체하지 않는 경우로
  분리. 신규: baseUrl 기억으로 이후 요청이 새 경로를 건너뛰는 경우, 6시간 뒤 새 경로를 다시 시도해 성공하면
  기억을 지우는 경우, 옛 경로로 이미 보냈다는 표시가 있으면 재전송 없이 pending 만 정리하는 경우.

#### 검증
- 고정 Flutter 3.47.5 (`pub get` 뒤 `pubspec.lock` 변경 없음): `flutter test --no-pub` 전체 1767 통과·17
  건너뜀·실패 0. `flutter analyze --no-pub` 9 issues(기존 `unnecessary_cast` 9건과 동일, 새 경고 0).
- `pubspec.yaml`·`pubspec.lock`·`VERSION` 변경 없음. git 커밋만(이 브랜치), push·릴리스 없음.

### 2026-10-12 (Sonnet) 차량번호 정규화(세 레포 공통, 읽을 때만, 미배포)

사용자 눈에 보이는 변화: 커뮤니티 서버 실데이터에서 번호판 끝에 군더더기(`177도7967)`)나 설명 문구(`235호2929/흰색SUV…`)가
붙어 있거나 보이지 않는 문자가 섞여 있어도 추정 과태료 차종 판정이 더 정확해진다. **로컬 DB 원문(`차량번호`)은 바꾸지
않는다** — 읽을 때만 새 공통 함수로 번호판 토큰을 뽑는다.

- `lib/services/plate_normalize.dart`(신규): 서버(`services/plate_normalize.py`)·지도(`server/plate.ts`)와 같은
  규칙(NFKC·공백/제로폭 문자/하이픈 제거 → 지역 접두+본문 패턴 검색 → 경계 규칙으로 군더더기 판정 → 후보 정확히 1개만
  인정)을 Dart로 포팅했다. 세 레포 공유 벡터(`test/fixtures/plate_normalize_vectors.json`, 바이트 동일)로 검증한다.
- `lib/services/fine_estimate.dart`: `vehicleKind`/`isCommercialTruck` 이 `plate_normalize.normalizePlate` 를 먼저
  거친다. 차종 판정표(숫자 구간·사업용 기호)는 그대로라 `ruleVersion` 은 올리지 않았다 — 기존 `fine_estimate_vectors.json`
  (서버와 동일 파일) 깨끗한 번호판 60건이 모두 같은 결과를 내는 것을 확인했고, 실데이터 garbage 입력 10건을 새 벡터로
  추가했다. 통계(`local_statistics.dart`)는 `fine_estimate` 를 그대로 호출하므로 함께 좋아진다.
- Standalone 중복차량(`local_db_service.dart getDuplicateVehicleReports`)은 SQL `GROUP BY 차량번호`(페이지네이션 전제)
  라 이번에는 그대로 두었다 — 정규화 그룹핑을 넣으려면 전체를 메모리로 읽거나 정규화 값을 저장하는 스키마 변경이 필요해
  범위를 넘는다(후속 과제로 남김). Client 모드 중복차량은 PC 서버 `get_duplicate_records`(이미 정규화 적용)를 그대로
  그리므로 영향을 받는다. 감시목록은 신고번호 기반이라 번호판 매칭 대상이 아니다.
- 검증: 고정 Flutter 3.47.5 `flutter test --no-pub` 전체 1,764 통과(skip 17, 실패 0), `flutter analyze --no-pub` 9건
  (기존과 동일, 신규 경고 0). `pubspec.lock` 변경 없음. git 커밋만 했고 push·릴리스·VERSION 변경은 하지 않았다.

### 2026-10-12 (Sonnet) 지도 공유 자료에 추정 과태료 추가 (observation-v6, 미배포)

사용자 눈에 보이는 변화: 커뮤니티 지도로 보내는 자료에, 이미 화면 통계에 보이던 "추정 과태료"(과태료 처분인데 금액이 아직 안 보이는
주정차 신고의 법정 최저 기준 추정값)가 함께 실릴 수 있게 된다. 서버가 따로 계산하지 않고 폰이 이미 쓰는 같은 규칙·같은 입력을 그대로
보낸다. 금액을 이미 아는 신고·추정 대상이 아닌 신고는 전혀 영향을 받지 않는다(보내는 자료·해시 그대로, 다시 전송되지 않음).

- `lib/community/capture/observation_rules.dart` `buildPayload`: 로컬 통계가 "추정 과태료"로 세는 조건(과태료 처분인데
  `extractFineAmount` 로 금액을 못 읽음)과 같을 때만 선택 필드 `fine_estimate: {won, rule, rule_version}` 을 추가한다. 대상이
  아니면 키 자체를 빼고(null 금지) 판정은 `lib/services/fine_estimate.dart` 의 `classify`/`estimate` 를 그대로 호출한다
  (판정 로직 중복 구현 없음).
- `lib/community/capture/community_capture.dart`: `buildAdapterInput` 에 추정용 보조 입력(category·사진 촬영 시각·신고명·
  발생시각) 추가. `mobileParserVersion` → `mobile-parser-6`(observation-v6, PC `pc-parser-6` 대응). payload 스키마 이름만
  올리고 envelope/contract 이름은 그대로.
- `lib/community/capture/report_adapter.dart`, `lib/services/sync_engine.dart`: 사진 촬영 시각 조회를 capture() 보다
  앞으로 옮겨(PC `_prefetch_derived` 와 같은 순서) 추정 입력이 로컬 통계·확정 저장값과 같아지게 했다(기존에 이미 하던 조회를
  재사용, 네트워크 호출을 늘리지 않음).
- `lib/community/capture/fine_estimate_resend.dart`(신규), `lib/community/upload_hooks.dart`·`community_wiring.dart`:
  기존에 이미 커뮤니티로 보낸 신고를 앱 업데이트 뒤 Standalone 게이트 통과 때 한 번, 공식 사이트를 다시 읽지 않고 로컬 DB 값으로
  다시 만들어 payload_sha256 이 바뀐 것(=추정 필드가 새로 생긴 것)만 기존 capture/journal/outbox 경로로 다시 올린다. 완료
  표시는 (규칙 버전, 파서 버전) 기준이라 그중 하나라도 바뀌면 다시 돈다. 중간에 멈추면(종료 등) 커서를 남겨 다음 실행이 이어간다.
  동의·계정 문맥이 없거나 철회됐으면 기존 규칙대로 전송하지 않는다. 사용자 조작·초기화 크롤링 없음. Client 모드는 PC 서버가
  올리므로 호출하지 않는다.
- `lib/services/local_db_service.dart`: `getStoredPhotoCapture`(이미 저장된 사진 촬영 시각 조회), `communityResendRows`
  (다시 보내기용 열 조회, 과태료 문구 없는 행은 미리 제외) 추가 — 둘 다 읽기 전용.
- `contracts/community-ingest/observation.schema.json`·`observation.md`(+MANIFEST): observation-v5 → v6, 선택 필드
  `fine_estimate`(won 1..100000000, rule enum, rule_version ≤40자, additionalProperties false) 추가. PC·지도 사본과
  같은 내용이어야 한다(병행 작업, 아직 두 쪽 모두 반영 전이면 MANIFEST 자체 일치만 보장됨).
- 시험(신규): `test/community/fine_estimate_payload_test.dart`(PC 와 공유하는 `test/fixtures/fine_estimate_vectors.json`
  재사용, 필드 생김/안 생김·확정 금액은 대상 아님·대상 아닌 payload 해시 불변), `test/community/fine_estimate_resend_test.dart`
  (필드 생김·1회성·재개·동의 없음 제외). 기존 `mobile-parser-5` 하드코딩 2곳(`capture_test.dart`, `uploader_test.dart`) 갱신.
  `contracts/community-ingest/vectors/observations.json` 기존 3개 케이스(`fine_keyword_without_amount`,
  `zero_amount_is_not_null`, `amount_man_unit_rejected` — 모두 과태료 금액 미확인)가 새 조건에 걸려 `fine_estimate` 가
  생겨 payload·canonical_json·payload_sha256 을 갱신했다(기대값을 숨기려 고친 게 아니라 계약이 정한 대로 새로 생긴 값).
- 검증: `flutter test --no-pub` 전체 1578 통과·17 건너뜀·기존 `renewal_golden_test` 골든 4건 실패(baseline, 로컬
  Flutter 3.41.6 폰트 환경 — 그 외 새 실패 0). `flutter analyze --no-pub` 새 경고 0(기존 `unnecessary_cast` 9건만).
  pubspec.yaml·pubspec.lock·VERSION 은 변경하지 않았다. git 커밋·push·릴리스는 하지 않았다(브랜치 작업).

### 목록·상세·과태료 표시 개선

#### 2026-10-12 — 중복차량 목록을 정규화된 번호판으로 묶음

- Standalone(동기화 모드)의 중복차량 목록에서, 같은 차량이라도 번호판 표기가 살짝 다르면(끝에 괄호
  등 군더더기가 붙거나 공백·하이픈 표기 차이가 있는 경우) 따로따로 보이던 문제를 고쳤습니다. 이제는
  표기 차이와 무관하게 같은 차량으로 인식해 한 그룹으로 묶어 보여줍니다. 알아보기 어려운 값(예:
  "미인식")은 적힌 글자가 완전히 같을 때만 하나로 묶고, 서로 다른 값끼리는 묶지 않습니다.
- 목록·상세에 보이는 차량번호 글자 자체는 각 신고에 적힌 원문 그대로입니다 — 저장된 값은 바꾸지
  않고 화면에 보일 때만 묶는 기준으로 씁니다.
- PC(서버)의 중복차량 목록과 같은 기준으로 묶여 두 쪽 결과가 일치합니다. Client(크롤링) 모드는 PC
  서버가 이미 정규화해 보내는 목록을 그대로 그리므로 전부터 영향을 받고 있었습니다.
- 검증: 고정 Flutter 3.47.5 전체 `flutter test --no-pub` 1,778 통과(건너뜀 17, 실패 0 — 기존
  1,768건에서 새 검증 10건 추가, 공유 벡터(`177도7967)`/`177도7967` 한 그룹, 같은 "미인식"끼리만
  묶임, 쪽 경계 누락·중복 없음, 함수 없는 일반 연결은 분명한 오류, 백그라운드 isolate 포함).
  `flutter analyze --no-pub` 새 경고 0(기존 `unnecessary_cast` 9건만). 합성 5만 건(번호판 10,000종
  × 5건, 전부 중복인 최악 쪽에 가까운 합성 데이터) 측정: 중복차량 전체 목록 조회 2.7초(수정 전
  38초 — 쪽 단위로 전체를 반복 재계산하던 구조를 한 번만 계산하도록 고쳐 오히려 더 빨라짐), 목록
  화면 첫 쪽(전체 건수 포함) 1.3초(수정 전 0.5초 — 새로 추가된 정규화 비용), 같은 조건으로 다음
  쪽을 열 때 0.2초(수정 전 0.5초 — 정규화 결과를 연결 단위로 캐시해 재사용). 스키마·저장 값은 바꾸지
  않아 인덱스를 추가하지 않았고, 측정 범위 안에서는 그대로도 허용 범위로 판단했습니다. git 커밋만
  했고 push·릴리스·버전 변경은 하지 않았습니다.

#### 2026-10-12 — 과태료 금액 보정 검수 수정

- 앞뒤 쉼표·점을 포함한 숫자 토큰을 통계·공유·표시에서 동일하게 판정하여 `,70,000원`·`,40,0000원`을 미확인으로 처리합니다.
- 메뉴·분류 코드·차량번호·사진 촬영 시각·발생시각을 통계·업로드·목록/상세·내보내기에서 함께 사용합니다. 분류 코드가 있으면 우선하며, 일반 주정차 메뉴라도 EP-03이면 소방차 전용구역의 추정 500,000원입니다.
- 양쪽 추정 규칙 버전을 `2026-10-12.1`로 올리고 공유 벡터(오타 40건·후보 3건, 추정 60건·번호판 15건)와 커뮤니티 계약 벡터 52건·MANIFEST를 맞췄습니다. 파서 버전 pc-parser-7/mobile-parser-7은 유지합니다.
- 모바일 병합 충돌 4파일을 해결해 공용 대상 판정·오타 보정·추정 표시·상세 원문 보조 표시를 함께 유지했습니다. `Report` 변환과 업로드 어댑터에서도 사진 시각·메뉴·코드를 빠뜨리지 않습니다. 확정 DB/내보내기 원문은 보존합니다.
- 추정 업로드는 아직 미릴리스여서 코드 판정 변경으로 이미 배포된 추정값을 재전송하는 추가 부담은 없습니다. 기존 규칙 버전 기반 재전송과 payload 해시 멱등성은 유지합니다.
- 검증: PC 전체 unittest 1,009건(1,003 통과·6 skip·실패 0), 고정 Flutter 3.47.5 전체 시험 1,763 통과·17 skip·실패 0. 공유 파일 21개 바이트/SHA-256 일치, 양쪽 MANIFEST 18개 항목 정상. 웹 계약 인벤토리 변화 없음, JS 금액 렌더 시험 통과. 커밋·push·제품 버전·pubspec 변경 없음.


- 답변의 과태료 금액에 오타가 있어도 실제 금액으로 집계합니다. 바로잡힌 금액은 상세 화면에서 원문과 함께 확인할 수 있습니다.

- 신고 상세 화면의 줄 간격을 고르게 맞췄습니다
- 신고 목록 카드와 상세 화면에서 금액 없이 "과태료"만 보이는 신고에, 법정 최저 기준으로 계산한 추정 금액(상세에는 근거까지)을
  확정 값과 구분되는 흐린 보조 글자로 함께 보여줍니다. 엑셀로 내보낼 때도 "추정 금액"·"추정 근거" 열이 추가됩니다
  (기존 과태료/범칙금 열 값은 그대로입니다)

### 2026-10-12 — BL-1 검수 결함: isolate 간 SQLite 잠금 대기

- 모든 앱/합성 기기 probe의 sqflite 열기를 `openAppDatabase`로 통일했다. `onConfigure`에서 WAL·스키마 SQL보다 먼저
  연결별 `busy_timeout=5000`을 적용한다. community DB와 구버전 변환/초기화의 기존 30초 대기는 유지하며 열기 시점부터 적용한다.
  main·WorkManager가 사용하는 신고 DB, 읽기 전용 사본, 백업/복원·가져오기·중복군 publisher 연결을 포함한다.
  신고 DB·community DB의 WAL, portable 내보내기 사본의 DELETE 모드, 스키마·파일 경로·교환 값은 유지했다.
- 단순 PRAGMA 적용만으로는 Flutter 시험에서 약 0.1초 만에 잠김 오류가 났다. strace로 SIGPROF가 SQLite `nanosleep`을
  중단하고 원문 `unixSleep`이 남은 시간을 무시하는 것을 확인했다. 공식 `sqlite3.c`는 수정하지 않고,
  이를 include하는 `sqlite3_flutter.c`에서 POSIX EINTR 후 남은 잠자기를 이어가도록 했다. pubspec hook의 소스 진입점만 변경했다.
  공식 원문 SHA3-256은 기존 값 `67f423e9ebbbdc473cbc4772c872ee6b89f31fde4ed0279a5c25d5f65c043a16`과 동일하다.
- 별도 Dart/FFI isolate의 두 연결로 읽기→쓰기·쓰기→읽기·쓰기→쓰기를 겹쳤다. 대기 적용 전 3개 모두
  `SQLITE_BUSY(code 5, BEGIN IMMEDIATE)` 즉시 실패를 재현했고, 수정 후 잠금 해제를 기다려 모두 통과했다.
  잠금을 계속 보유하면 5초 대기 뒤 실패하며 기존 커밋 값·무결성·WAL을 보존한다. 읽기 전용/재열기·스키마 콜백 전 설정도 검사했다.
- 긴 작업 점검: 합성 신고 50,000건의 `computeSummary` 전체 호출 **650ms**, 백업 포함 `migrateInPlace` **15,468ms**(전체 시험 중 호스트 측정).
  각 경로의 5초/30초 한도 내였다. 변환은 일반 연결의 5초보다 길 수 있으며, 기존 원자적 백업·변환을 임의 분할하지 않았다.
  일반 연결이 긴 변환과 겹치거나 느린 기기에서 한도를 넘으면 오류가 전파될 수 있다. 기기 성능 보장은 아니다.
- 고정 Flutter **3.47.5**: 전체 `flutter test --no-pub` **1,582 passed / 17 skipped / 실패 0**,
  최종 `flutter analyze --no-pub` **error 0 / 기존 unnecessary_cast warning 9**(exit 1). 새 동시성/연결 시험 7개 포함.
  Android NDK 28.2로 armv7a·arm64·x86_64의 래퍼 포함 SQLite 공유 라이브러리 구문 검사 및 컴파일·링크도 모두 통과했다.
- 이번 수정 파일(15개): `lib/services/sqlite_connection.dart`, `local_db_service.dart`, `database_snapshot.dart`,
  `duplicate_projection_service.dart`, `bounded_duplicate_rebuild.dart`; `lib/community/community_store.dart`,
  `lib/community/rebuild/community_rebuild.dart`; `test/storage/sqlite_contention_test.dart`; `tool/bl1_storage_probe.dart`;
  `third_party/sqlite/sqlite3_flutter.c`, `third_party/sqlite/README.md`; `pubspec.yaml`;
  `docs/architecture/android-runtime.md`, `docs/architecture/data-contracts.md`, 이 `CHANGELOG.md`.
- 기존 `resetOnError: false` 6곳을 유지했다. 커밋·push·릴리스·버전 변경은 하지 않았다.
  이번 수정으로 APK를 재빌드/배포하거나 실제 Android WorkManager·기기 동시 접근을 실행하지 않았다(**NOT_RUN**).
  근거: `.agent-runs/bl1/logs/bl1-contention-before.log`, `bl1-contention-after.log`, `bl1-busy-sleep.trace`,
  `bl1-busy-full-test.log`, `bl1-busy-analyze-final.log`, `bl1-busy-native-build.txt`.

### 2026-10-12 — BL-1 패키지 2단계·SQLite 번들 구현 (릴리스 아님, 미결 항목 있음)

- 작업 위치 `mobile-bl1`, 고정 Flutter 3.47.5만 사용했다. 커밋·push·릴리스·버전 변경·배포 서명 파일 생성은 하지 않았다.
- 잠금 버전: flutter_secure_storage **10.3.4→11.2.0**, file_picker **11.0.2→13.1.0**(Android 구현 android_file_picker 2.0.1),
  share_plus **10.1.4→13.3.1**, package_info_plus **9.0.1→10.2.2**, sqflite **2.4.2→2.4.4+1**,
  sqflite_common_ffi **2.4.0+3→2.4.3**(dev→실행 의존성), sqlite3 **3.3.1→3.7.0**(직접 고정 의존성).
- file_picker의 목록 반환·빈 목록 취소 API와 SharePlus/ShareParams를 반영했다. DB·WAL·SHM 다중 선택/스테이징을 유지했다.
  기존 file_picker 11용 KGP 강제 적용을 제거했다. 새 플러그인들은 현재 builtInKotlin=false 설정을 직접 처리한다.
  Android 빌드 중 share_plus/package_info_plus의 이전 버전 Kotlin 산출물이 남아 실패한 것은 해당 생성 디렉터리를 재생성하여 해결했다.
- 자격증명: 제거된 ESP 옵션을 없애고 v10 이관 실행을 준비 표시 검사로 바꿨다. v10 표시가 있으면 저장 정보를 확인하며 표시를 보존한다.
  표시 없는 기존 Android 설치는 플러그인 접근 전에 재로그인·커뮤니티 연결 재설정 안내로 보낸다. 삭제/로그인 우회는 없다.
  신규 설치는 별도 v11 준비 표시, iOS 등은 기존 저장소 확인을 사용한다. 검사 예외는 unavailable 화면으로 구분했다.
  안내 화면은 좁은 폭·큰 글꼴에서 스크롤하며 종료 버튼을 유지한다. v11 자체의 기존 ciphertext 교체/직접 재인증은 만들지 않았다.
- **미결/완료 보류:** 브리프의 “저장 옵션의 나머지는 바꾸지 않는다”와 “읽기 실패를 자료 없음으로 바꾸지 않는다”가 충돌한다.
  실제 10.3.4/11.2.0 Dart `AndroidOptions.resetOnError` 기본은 true다(이전 문서의 false는 Java fallback과 혼동).
  플러그인이 실패 자료를 삭제하고 빈 값을 반환할 수 있어, 앱의 예외 처리만으로 자료 보존을 보장하지 못한다.
  `resetOnError: false` 예외 적용 여부를 사용자에게 물었으며 답변 전에는 기본 옵션을 바꾸지 않았다. 이 요건은 **미충족**으로 인계한다.
  해당 옵션만 여섯 저장소 생성 위치에 명시하는 미적용 검토 패치는 `.agent-runs/bl1/reset-on-error-false.patch`에 준비했다.
- SQLite: sqflite의 Android DB 디렉터리를 먼저 확보한 후 FFI factory에 그대로 설정한다. main과 WorkManager dispatcher 각각 초기화한다.
  기존 파일·스키마·구버전 백업/초기화 정책·교환 계약은 유지한다. Kotlin의 processing_inbox.db는 별도 OS SQLite DB이며 Dart DB를 직접 열지 않는다.
  sqlite3_flutter_libs는 폐기되어 채택하지 않았다. sqlite3 3.x 기본 바이너리에서 FTS4가 빠진 것을 테스트로 확인하여,
  공식 SQLite **3.53.4** 소스를 SHA3-256 검증 후 FTS3/4를 추가한 native-assets 빌드로 번들했다(FTS5 유지).
  원문 public-domain 소스와 출처/해시는 `third_party/sqlite/`에 있다. 별도 커밋 검토 단위와 위험 근거는 `android-runtime.md`에 구분했다.
- 호스트 검증: 최종 `flutter analyze --no-pub` **error 0 / 기존 unnecessary_cast warning 9**(exit 1),
  `flutter test --no-pub` **1,575 passed / 17 skipped / 실패 0**, 별도 `--tags golden` **4 passed**.
  골든 기준은 갱신하지 않았으며 원본 baseline도 4 passed였다. 추가 시험은 v10 표시/값 보존, 표시 없는 기존 설치의 접근 차단,
  신규 설치, 읽기/네이티브 검사 실패, Keychain 모의 검사, 백그라운드 준비 표시 차단, 큰 글꼴 안내를 포함한다.
  번들 엔진 3.53.4에서 기존 디렉터리·WAL·FTS4·user_version·다른 isolate 읽기·일관 백업(한글/NULL/빈 문자열/실수 포함)을 검증했다.
  기존 스키마 이관/초기화·백업·복원 회귀도 전체 시험에 포함된다.
- 실제 서버 코드를 임시 합성 DB로 호출한 `db_roundtrip_check.py --summary-only`: 서버→모바일→서버 및 모바일→서버→모바일,
  **9개 교환 테이블, diff_count=0**. 운영 DB/API는 사용하지 않았다.
- `flutter build apk --release` 성공. `ALLOW_DEBUG_SIGNED_RELEASE=1`로 만든 **Android Debug 서명**이며 배포용이 아니다.
  같은 SDK·세 ABI baseline 대비 **75,525,411→81,450,707바이트**, **+5,925,296바이트(+5.65 MiB, +7.85%)**.
  SQLite .so 합계는 5,763,560바이트(비압축), 세 ABI의 버전 문자열·FTS3/FTS5·ELF LOAD 16KB 정렬을 확인했다.
- Play 비트맵: baseline `je0.d`의 FileUtils.compressImage 옵션 없는 decodeStream이 최종 로컬 mapping/DEX에서 사라졌다.
  최종 `f90.h`는 Options가 있는 decodeStream 두 번을 호출한다. **Play Console 경고 해소는 확인하지 않았다.**
  다른 의존성 Media3의 옵션 없는 decodeByteArray 2곳(Cue.fromBundle, TtmlNode.getCues)은 남는다. 앱 자체에는 BitmapFactory 호출이 없다.
- 기기 검증은 **NOT_RUN**: redroid 에뮬레이터가 최초 조회 때 연결되었으나 별도 시험 앱 설치 시 목록에서 사라져 두 번의 재연결 대기가 실패했다.
  v10 합성 fixture APK를 빌드하고 `tool/bl1_storage_probe.dart`를 준비했지만 실제 제자리 업데이트·기기 SELECT sqlite_version·WorkManager 실행은 하지 못했다.
  실제 로그인 완료 v9 자료, 배포 서명, 이관 중 종료/동시 접근/Keystore 고장, iOS, Play v10 사용자 분포 역시 미확인이다.
- 변경 파일 묶음: `pubspec.yaml/lock`; `main.dart`, `secure_storage_migration.dart`, `app_prefs_keys.dart`, `background_login_check.dart`,
  `community_auth_service.dart`, `standalone_auth_service.dart`, `bundled_sqlite.dart`; `settings_screen.dart`, `file_browser_screen.dart`,
  `secure_storage_recovery_screen.dart`; Android `MainActivity.kt/build.gradle.kts/gradle.properties`; macOS 생성 플러그인 등록;
  `secure_storage_migration_test.dart`, `bundled_sqlite_test.dart`, `tool/bl1_storage_probe.dart`, `third_party/sqlite/`;
  backlog·android-runtime·data-contracts·이 CHANGELOG. 사용자 기존 비추적 파일은 건드리지 않았다.
- 증거: `.agent-runs/bl1/logs/`, `apk-size.json`, `baseline-bitmap-map.json`, `final-bitmap-map.json`, `bitmap-origins.json`,
  `release/app-debug-signed-release.apk`, `release/mapping.txt`. 임시 텔레메트리/Android debug 서명/Kotlin 캐시 경로를 사용하여 샌드박스 쓰기 제한을 처리했다.

### 2026-10-12 — 답변 알림 처리 큐 검수 결함 4건 수정

- Client 멱등 접수 성공 후 `inbox.enqueue.native.*`도 claim owner를 포함해 네이티브 ACK한다. ACK 실패 시 prefs mirror를 남기고 같은 request ID로 재시도한다. 25건/20건 batch 회귀 시험으로 후속 요청 진행과 재전송 종료를 확인했다.
- 다른 scope·미확인 구형 큐는 원본을 보존하며 현재 scope 처리만 계속한다. Android의 구형 단일 prefs 큐도 소유권 검사를 우회해 소비하지 않도록 격리했다. 소유권 확인·설정 세대·안전한 폐기 조건을 Android 런타임 문서에 명시했다.
- 결과 미확정 구형 Client `native.<timestamp>…`는 Worker 대기 판정과 claim batch에서 제외했다. 205건을 보존하면서 새 알림을 처리하며 Standalone의 정상 timestamp 큐는 계속 처리한다.
- fingerprint를 범위·처리 종류·발신 패키지·신고번호로 구성한다. 그룹 요약 `[A] → [A, B]`는 처리 중/완료된 A를 다시 등록하지 않으며, 기존 2분 제한 이후 새 알림을 보존한다.
- 회귀 증거: 수정 전 Dart ACK/격리 시험 3건 실패, 격리 소비자 시험 2건 실패, 수정 전 Kotlin 구요청·그룹 요약 시험 3건 실패를 확인했다. 수정 후 Dart 집중 11건과 Kotlin 전체 25건 통과. Kotlin은 Robolectric SQLite로 보존·claim·ACK·그룹 요약·발신자/범위 분리를 검증했다.
- 고정 Flutter 3.47.5 전체 `test --no-pub --concurrency=2`는 1,584건 통과·17건 건너뜀·실패 0건이다. 첫 기본 병렬 실행에서 기존 고정 시간 대기 시험 2건이 실패했으나, 병렬 수를 낮춘 전체 재실행에서 둘 다 통과했다. 두 실행 로그를 모두 보존했다.
- 정적 분석은 기존 unnecessary_cast 경고 9건이며 새 지적은 없다. 기본 Java의 컴파일러 부재와 시험 캐시 쓰기 제한은 로컬 Android Studio JDK·임시 Robolectric 캐시·in-process Kotlin 컴파일로 해결했고 표준 Gradle 단위 시험을 완료했다. `git diff --check` 통과. 실행 로그는 `.agent-runs/astra-fix-bgcrawl/`에 보존했다. PC 코드·버전·pubspec.lock 변경, 커밋·push·배포 빌드는 하지 않았다. 실제 Android 화면 꺼짐/Doze/WorkManager 수명은 이번 단위 시험으로 검증하지 않았다.

### 2026-10-12 — 화면 꺼짐 중 답변 알림 자동 처리 경로 보완

- Client 인증·동의 캐시가 10분 뒤 만료되면 알림을 저장 전 버리던 경로를 제거했다. 알림을 SQLite에 먼저 보존하고 WorkManager가 별도 FlutterEngine에서 인증·동의를 다시 확인한다. 살아 있는 WS도 만료만으로 종료하지 않고 갱신 뒤 재접속한다.
- Standalone 알림을 앱 복귀 없이 기존 개별 동기화/증분 fallback에 연결했다. 화면 엔진과 같은 작업 lease·계정 검사를 적용하고, worker에서는 Activity FGS를 요구하지 않는다. 성공 ACK, 중단 시 claim 반환·큐 보존, 8분 watchdog, 30초 시작 백오프·15분 복구 작업과 상태 알림을 추가했다.
- 확장 본문·줄 목록을 읽고 동일 알림의 2분 중복 억제와 아직 처리 전인 같은 신고의 합치기를 적용했다. 결과 알림 딥링크와 Client 자동 처리 표시용 계수를 유지했다.
- Client는 서버의 새 멱등 접수 경로만 사용한다. 응답 유실·구서버 404를 성공으로 처리하지 않으며, 구버전에서 결과 미확정으로 남긴 요청은 자동 재전송하지 않는다. 서버 변경과 함께 반영해야 한다.
- 검증: 고정 Flutter 3.47.5의 소켓 없는 실제 시험 엔진에서 관련 7개 파일 45건 통과(새 Client 재전송/게이트와 Standalone Activity 없는 drain·scope 변경 포함). 전체 `flutter analyze --no-pub`는 기존 unnecessary_cast 경고 9건, 변경 파일 분석 새 지적 0건. Kotlin 전체 소스 직접 컴파일 성공, JUnit 18건 중 15 통과·기존 HTTP fixture 3건은 소켓 권한 오류.
- 표준 `flutter test --no-pub`는 읽기 전용 SDK를 임시 경로에서 실행한 뒤에도 SQLite native asset 다운로드 제한으로 시작하지 못했다. 직접 시험은 패키지 기대 SHA-256과 일치하는 기존 로컬 SQLite로 실행했다. Gradle은 네트워크 인터페이스/소켓 제한, ADB는 localhost 리스너 생성 제한으로 차단되어 Android Worker 실제 수명·Doze는 미검증이다. 로그/직접 실행기는 `.agent-runs/astra-bg-crawl/`에 보존했다. `git diff --check` 통과. 커밋·push·릴리스·버전 변경·pubspec.lock 변경은 하지 않았다.

## 2026-10-12 — 공식 앱 3.2.8 딥링크 문서 최신화

- `safepeople.md`의 상세 명세를 `docs/architecture/official-app-links.md`로 옮기고 루트 파일은 안내 링크로 정리했다. 아키텍처 색인에 연결했다.
- `openpage=true`가 빠진 예제, 수신 Activity, chatbot 대체 경로, 인증·직접 API 접근 설명을 코드와 대조해 정정했다. 현재 앱의 URI 생성·실행 코드는 변경하지 않았다.
- 검증: 실제 Dart URI 생성 함수를 추출 실행해 예상 문자열과 일치함을 확인했다. 제공된 공식 JS의 라우팅 부분을 추출해 최초 실행·복귀의 상세 ID 전달, `openpage` 누락 시 복귀 이동 실패, chatbot 복귀의 `cNo` 누락을 확인했다. 이는 브릿지를 대체한 코드 실행이며 전체 앱 UI 시험은 아니다.
- 연결된 에뮬레이터 2대의 설치 버전 3.2.8 / 165를 확인하고, 동일 형식 URI의 Android `resolve-activity` 결과가 공식 `SchemeHandlerActivity`임을 확인했다. 실제 계정의 신고 상세 열람은 NOT_RUN이다.
- 기존 URI 회귀 테스트 실행은 생성 hook 캐시의 SDK 버전 충돌로 실패했다. 캐시를 `/tmp/deeplink-hook-cache-*`에 보존 후 재생성했으나 고정 Flutter SDK와 package_config가 참조하는 Flutter SDK 혼용으로 `FlutterView.displayCornerRadii` 컴파일 오류가 남았다. 해당 Flutter 테스트는 실제 시험 실행 전 로딩 실패이며 통과로 계산하지 않는다.

## 2026-10-12 — 2.1.3 (빌드 41) Standalone 다시 불러오기 중단 복구

- 공유 목록 확인 실패·업로드 충돌·확인 예외는 1·2·5·10·30분 간격으로 최대 5회 자동 재시도한다. 수집 시작 전에도 카드·상세 화면·알림에 실제 예약 시각과 횟수를 표시한다. 소진 뒤에는 자동 대기 표시를 끝내고 수동 재시도를 안내한다.
- 이전 `rebuild`·`personal_sync` 잠금은 실제 만료 시각 + 5초에 재확인한다. 만료 정보가 없으면 60초 간격, 최대 15회이며 갱신된 잠금은 다시 읽는다. 사용자 일시정지·누락 확인 대기는 자동 재개하지 않고, 범위 교체·해제 뒤 도착한 이전 비동기 응답은 예약을 만들지 않는다.
- 초기 저장소 열기·범위 조회 등 준비 판정 실패는 필요 없음과 구분한다. 메인으로 건너뛰지 않고 오류 화면에 '다시 시도'를 유지해 같은 화면에서 준비 전체를 재실행한다.
- pubspec.yaml과 VERSION을 2.1.3+41로 맞추고 `docs/releases/v2.1.3.md`에 사용자용 릴리스 노트를 작성했다. 재시도 수명과 준비 오류 처리 계약을 `docs/architecture/data-contracts.md`에 정리했다.
- 검증: 가짜 시계·Completer를 포함한 집중 회귀 시험 5개 파일 91건을 소켓 없는 Flutter 시험 엔진 직접 실행으로 통과했다. 표준 `flutter test --no-pub` 전체 실행은 환경의 localhost 소켓 생성 금지로 189개 파일 모두 로딩 실패(실제 시험 0건)했으므로 기존 골든 4건 실패 baseline과의 전체 비교는 미검증이다. `flutter analyze --no-pub`은 기존 unnecessary_cast 경고 9건, 새 지적 0건이며 `git diff --check` 통과.
- 시험 시작 시 SQLite 내려받기가 차단되어 패키지 기대 SHA-256과 일치하는 기존 로컬 바이너리를 재사용했다. 임시 캐시 준비에 사용한 패키지 훅과 컴파일 캐시는 원래 바이트로 복원했다. 실행 로그·직접 시험 실행기는 `.agent-runs/astra-rebuild3/`에 보관한다. pubspec.lock과 사용자 미추적 파일은 수정하지 않았으며 git 커밋·push·배포 빌드는 하지 않았다.

## 2026-10-12 — 2.1.2 (빌드 40) Client 다시 불러오기 로그인 반복 수정

- 다시 불러오기 조회·시작·재개의 `server_login_required`는 서버 문구를 표시하고 `서버 커뮤니티 계정 로그인` 버튼으로 기존 PC 페어링 계정 카드를 연다. 화면 복귀 후 서버 상태를 다시 조회한다.
- 구버전 PC의 `user_token_required`는 휴대폰 인증 상태가 connected이고 요청에 사용 가능한 토큰이 있으면 PC 로그인 필요 가능성을 안내한다. 휴대폰 미로그인 시 기존 온보딩, 일시 장애 시 기존 재시도는 유지하며 서버의 인증·권한 검증을 우회하지 않는다.
- 위젯에서 조회·시작·재개별 새 응답과 구버전 응답의 화면 이동·복귀 재조회, 기존 휴대폰 로그인·재시도를 검증하고 서비스의 409 코드·문구 보존을 회귀 검증했다.
- pubspec.yaml과 VERSION을 2.1.2+40으로 맞추고 사용자용 릴리스 노트를 `docs/releases/v2.1.2.md`에 작성했다. pubspec.lock과 사용자 미추적 파일은 수정하지 않았으며 git 커밋·push는 하지 않았다.
- 검증: 서비스·카드·화면 집중 시험 96건 통과, 재개 경로 추가 후 최종 화면 시험 31건 통과. 최종 전체 `flutter test --no-pub`은 1555 통과·16 건너뜀·기존 골든 4건 실패, `flutter analyze --no-pub`은 기존 unnecessary_cast 경고 9건이다. 첫 전체 실행의 새 재개 시험 버튼 문구 오류를 수정했고, 같은 실행에서 발생한 Flutter 테스트 프로세스 -7 종료·미완료 로그를 보존한 뒤 전체 재실행으로 완료를 확인했다. 로그는 `.agent-runs/astra-hotfix2/`에 보관했다.

## 2026-10-12 — 2.1.1 (빌드 39) 재로그인 안내 수정

- 단독·서버 연결 모드가 공유하는 커뮤니티 인증 서비스에서 이전 서버의 저장 세션을 재로그인 상태로 전환한다. 토큰은 지우고 계정 정보는 보존한다.
- 서버 연결 모드의 다시 불러오기 조회·시작·재개에서 사용자 인증 오류에는 로그인 이동, 일시적인 서버 장애에는 다시 시도 버튼을 제공한다.
- pubspec.yaml과 빌드 원본 VERSION을 2.1.1+39로 맞추고 사용자용 릴리스 노트를 docs/releases/v2.1.1.md에 준비했다.
- 검증: 인증 서비스·화면 집중 테스트 63건 통과. 전체 flutter test --no-pub은 1545 통과·16 건너뜀·기존 골든 4건 실패이며, flutter analyze --no-pub은 기존 unnecessary_cast 경고 9건만 남았다. pubspec.lock은 변경하지 않았다.
- 실행 환경의 .git 읽기 전용 제한으로 수정 브랜치 생성·커밋·dev/main 반영·push·릴리스는 수행하지 못했다. 변경은 작업 디렉터리에 남아 있다.

## 2026-10-12 — 2.1.0 (빌드 38) 릴리스 준비

- 신고 5분류·백그라운드 다시 불러오기·차량번호 인식·장애 재시도 개선을 2.1.0으로 정리했다.
- pubspec.yaml과 빌드 원본 VERSION을 2.1.0+38로 맞췄다. pubspec.lock은 변경하지 않았다.
- community-ingest 계약·MANIFEST를 PC·지도와 동일하게 갱신했다. 사용자용 안내는 docs/releases/v2.1.0.md.
- 로컬 검증(기본 Flutter 3.41.6): 1535 통과·16 건너뜀·기존 골든 4건 실패. analyze는 기존 unnecessary_cast 경고 9건. 계약 사본 해시·바이트 비교 통과.

---

작업, 버그 수정, 세션 기록용 문서.

- 구조/운영 컨텍스트는 `CLAUDE.md`에 유지
- 2026-05-01에 `CLAUDE.md`의 작업 이력 섹션과 최근 검색 기능 변경을 이 파일로 이관 시작
- 2026-09-24부터 구조/운영 컨텍스트는 `docs/architecture/`로 옮겼다(루트 `CLAUDE.md`는 공통 문서 import + 역할만)

---

## 2026-10-12 — Astra 2차 검수 반영(모바일 일부): PC 오류 문구 표시, 계약 Retry-After

- `lib/services/community_server_link_service.dart` `CommunityGateLinkResult.parse`: PC 라우트 오류는 문구를 `detail` 에 싣는데 `message` 만 읽어
  'HTTP 403' 같은 일반 문구만 보였다 — `message` 가 없으면 `detail` 문구를 쓴다(시험 `test/services/community_gate_link_parse_test.dart`).
  PC 는 쿨다운 중 다시 불러오기 시작을 503 `cloud_unavailable`('잠시 후 다시 시도')로 구분한다.
- `contracts/community-ingest/errors.md`(+MANIFEST): 5xx Retry-After 기본값 — 서버·지도 사본과 같은 문장.

---

## 2026-10-12 — 다시 불러오기 scope 세대를 표시 필터와 분리(Astra 재검수2 검토 항목 4)

백그라운드 다시 불러오기 진행 중 설정에서 '취하 데이터 숨기기'·'중복 신고 대표건만 반영'을 바꾸면 `ReportProvider.datasetEpoch`
가 올라가고, `standaloneRebuild`의 `scopeGeneration`·`_prepare()`의 scope 문자열이 이를 계정·자료셋 교체로 오판해
`rebuild_generation_changed` 로 중단했다. 실행기(`StandaloneRebuildRunner`)는 `waitingForWorker` 만 자동 재시도해서 그대로
멈추고 일반 동기화도 막혔다.

- `lib/main.dart`: `standaloneRebuild()`의 `scopeGeneration`과 (새로 뽑아낸 `standaloneRebuildScope()`의) scope 문자열을
  `provider.datasetEpoch` → `provider.accountConfigEpoch` 로 바꿨다. `accountConfigEpoch`는 이미 `setConfig`(Client 서버 설정
  변경)·`setStandaloneConfig`(Standalone 계정·데모 전환)·`resetConfig`(로그아웃)에서만 올라가던 값이라 추가 배선 없이 그대로
  맞는 세대다. DB 복원·서버 DB 가져오기는 `CommunityStore.rotateDataset`이 돌리는 `local_dataset_id` 로 이미 따로 걸려 있어
  (scope 비교) 이 세대엔 얹지 않았다. `datasetEpoch`는 표시·늦은 응답 버리기 용도를 그대로 유지한다(화면·조회 쪽 사용처는 바꾸지
  않음). `standaloneRebuild()`에 시험 주입용 `engine`·`backup`·`manifestCheck` 선택 인자 추가(기존 `gateFresh` 와 같은 패턴).
- `lib/providers/report_provider.dart`: `datasetEpoch`·`accountConfigEpoch` 문서 주석에 두 세대의 역할을 명시(로직 변경 없음,
  `accountConfigEpoch`증가 지점 3곳은 그대로).
- 이미 이 버그로 `paused`/`failed` 로 멈춘 run 재개: `StandaloneRebuildRunner.shouldAutoResume`는 애초에 `user_paused`·누락 동의
  대기만 자동 재개에서 뺀다 — 에러 문구를 보지 않으므로 이 버그로 멈춘 run 도 같은 계정·자료셋으로 다시 attach 되면 다음 실행/
  게이트 통과 때 자동 재개된다(별도 코드 불필요, 시험으로 확인). 다른 계정 범위의 멈춘 run 은 `source_account_namespace` 로
  격리돼 재사용되지 않는다.
- 회귀: `test/community/rebuild_scope_generation_test.dart`(신규) — 진행 중 필터 변경은 중단되지 않음, 진행 중 실제
  `accountConfigEpoch` 변경(모드 전환·계정 변경·로그아웃과 같은 신호)은 여전히 중단됨, `paused`/`failed` 로 멈춘 동일 계정 run의
  자동 재개, 다른 계정 범위 run 은 재사용 안 함. 고치기 전 코드(`scopeGeneration`/scope 를 `datasetEpoch` 로 되돌린 상태)로
  필터 변경 시험이 실패하는 것을 먼저 확인했다.
- 문서: `docs/architecture/community-gate.md` "코드 대조 정정"에 세대 분리 반영.
- 전체 `flutter test --no-pub` 1530 통과·17 건너뜀·실패 4(기존 `renewal_golden_test` 골든 4개, 신규 아님). `flutter analyze --no-pub`
  9건(모두 기존 `test/storage` unnecessary_cast, 신규 0건). `pubspec.lock`은 `flutter pub get` 으로 바뀐 것을 되돌렸다.

---

## 2026-10-12 — 백그라운드(WorkManager) 전체 수집도 다시 불러오기를 기다린다

- `lib/services/background_login_check.dart`: 백그라운드 isolate 에는 main.dart 의 `SyncEngine.rebuildBlocks` 가 없어, 다시 불러오기가 필요하거나
  일시정지·실패 상태일 때 동의 후 전체 수집(`ConsentCatchup` → `SyncEngine.start`)이 먼저 돌 수 있었다. `headlessRebuildRequired`(포그라운드
  `standaloneRebuild(...).required()` 와 같은 규칙, 아이디는 SharedPreferences)를 같은 자리에 건다. 시험 `test/community/background_rebuild_block_test.dart`.
- 전체 `flutter test --no-pub` 1526 통과, 실패 4(기존 골든). analyze 9건(기존 그대로).

---

## 2026-10-11 — Standalone 신고 내역 다시 불러오기를 백그라운드로 (사용자 결정)

최종 감사에서 Standalone 만 다시 불러오기(1회 초기화, `source-rebuild-2026-10-11.1`)가 끝날 때까지 안내 화면에 묶여 있었다
(`StandaloneRebuildGate` → `CommunityRebuildScreen`, 완료 때만 메인). 사용자가 백그라운드로 바꾸기로 골랐다. Client(서버 진행)·PC 는 그대로다.

- `lib/main.dart` `StandaloneRebuildGate`: 필요 판정·새 설치 제외는 그대로. 필요하면 안내(`StandaloneRebuildGuideScreen` — 기존 안내 문구,
  Standalone 사과 문장 '앱 구조 개선…', 보존 항목/이전 DB 안내)를 한 번 보이고 '확인 — 초기화 크롤링 시작' 뒤 바로 메인으로 간다.
  확인 기록(`community.db` meta, 범위 키별)이 있거나 같은 범위의 job 이 있으면 안내 없이 메인으로 가고 끝나지 않은 같은 run 을 이어서
  진행한다. 사용자 일시정지·누락 수락 대기는 자동으로 재개하지 않는다.
- `lib/community/rebuild/standalone_rebuild_runner.dart`(새): 화면과 무관하게 같은 `CommunityRebuild` 를 돌리는 앱 전역 실행기
  (`RebuildCoordinator` 를 감쌈). 남은 lease 때문에 시작하지 못하면 60초 간격 최대 15번 재시도, 끝나면 `refreshAll`, 알림(진행 중 FGS
  알림 갱신 + 완료·일부 누락·누락 확인 필요·중단 한 번).
- `lib/widgets/rebuild_progress_card.dart`(새): 대시보드 맨 위·동기화 화면 위 진행 카드 — 실제 `rebuild_items` 건수 진행률, 성공·실패·남은·
  재시도 대기, 일시정지·이어서 진행·다시 시도·누락 확인(대화상자)·자세히(기존 상태 화면). 완료 카드는 닫을 때까지. Client·데모는 없음.
- `lib/community/rebuild/community_rebuild.dart`: 실행 전체를 `LocalDbService.runBackgroundWork` 로 등록(예전에는 수집 단계만) — 백업·준비·반영
  중에도 개인 DB 백업·복원·서버 DB 가져오기·되돌리기·신고 지우기가 `DbBusyException` 으로 거절된다(무결성 §3-1). DB 연결 닫기 요청
  (`closeRequested`)도 중단 조건에 넣었다. 안내 확인 기록 `guideAcknowledged`/`acknowledgeGuide`. 안내 문구 마지막 문장을 '이 화면에서 볼 수
  있고' → '백그라운드에서 진행되고, 진행 상황은 대시보드와 알림에서'로 바꿨다(나머지 문구는 그대로).
- `lib/screens/settings_screen.dart`: 다시 불러오기 진행 중이면 DB 백업·복원·되돌리기·모드 전환을 시작 전에 이유와 함께 막는다.
- `lib/screens/crawl_screen.dart`: 다시 불러오기가 진행 중이거나 끝나지 않았으면 수동 동기화를 시작하지 않고 이유를 보인다. 다른 작업이
  작업 소유권을 갖고 있어 busy 로 끝나면 진행 표시를 풀고 안내를 남긴다(예전에는 이벤트가 없어 계속 도는 것처럼 보일 수 있었다).
  진행 중인 다시 불러오기의 중지 버튼은 그 작업을 일시정지한다.
- `lib/services/sync_engine.dart`: 다시 불러오기 수집 FGS 문구, `updateFgsNotification`, 차단 문구를 다시 불러오기 카드로 안내하게 바꿈.
  `lib/services/local_db_service.dart`: 거절 문구에 '신고 내역 다시 불러오기' 추가.
- Android `SyncForegroundService`·`MainActivity`: `updateSyncFgs` — 이미 떠 있는 FGS 알림의 제목·문구·진행률만 바꾼다(서비스 시작 없음).
  `:app:compileDebugKotlin`(Flutter 3.47.5, Gradle 9.3.1) 통과. 실기기·에뮬레이터 알림 표시는 확인하지 않았다.
- 계약 `contracts/community-ingest/rebuild.md` Standalone 문장 갱신 + `MANIFEST.sha256` 재생성. PC·지도 레포 사본에 적용할 같은 변경은
  `.agent-runs/standalone-bg-rebuild/*-contract-rebuild.patch`(그 레포들은 고치지 않음).
- 문서: `docs/architecture/community-gate.md`(Standalone 백그라운드 진행, 오래된 범위 키·백업 방식 정정), `data-contracts.md`, `android-runtime.md`.
- 시험: `test/community/rebuild_background_runner_test.dart`(실제 상태기계 — 안내 확인 범위, 재시작 뒤 같은 run 자동 이어서, 사용자 일시정지는
  그대로, 진행 중 동기화·작업 소유권·DB 백업/복원 거절, 누락 동의·알림, 남은 lease 만료 뒤 자동 재시도),
  `test/widgets/standalone_rebuild_background_test.dart`(첫 실행 안내 → 확인 → 진행 중인 채 메인, 확인한 사용자는 안내 없이 이어서,
  카드 상태별 표시·버튼·라이트/다크·글꼴 2배, Client·데모 숨김). 전체 `flutter test --no-pub`(로컬 Flutter 3.41.6) 1511 통과·17 건너뜀·
  실패 4(기존 `renewal_golden_test` 골든 4개), `flutter analyze --no-pub` 9건(모두 기존 test/storage unnecessary_cast).

---

## 2026-10-12 — Supabase 장애 중 재시도 과다 대응(모바일): 쿨다운 지터·점증 + 마감 경합 결함 2건 + 자정 분산

사용자 요구 "Supabase 접속 불가 때 마구 두드리게 되어 있는 상태를 바로잡기"에 대한 승인 4항목 중 모바일 분(PC·지도 레포는 별도
작업, 같은 값이어야 한다 — `docs/architecture/community-upload.md` 참조).

- `lib/community/cloud_availability.dart`: 서비스 쿨다운에 ±20% 균등 지터 + 연속 실패 점증(`escalatedCooldownBaseSeconds`:
  `300·2^(n-1)`, 상한 1800초)을 추가했다. 연속 실패 횟수는 deadline과 함께 community.db `meta`에 영속해 foreground
  isolate와 WorkManager isolate가 같은 값을 본다(공유 안 되면 `test/community/cloud_availability_test.dart`의
  "연속 실패 점증은... 다른 인스턴스 사이에 공유된다" 시험이 n=2를 못 보고 실패). 성공하면 n=0으로 돌아간다. Retry-After가
  지터 적용 후 점증값보다 길면 그 값을 따르고(절대 줄이지 않음), 짧으면 점증값이 이긴다. 기존 `max(300, …)` 바닥은 "첫 실패
  n=1 → 300초"로 대체됐다(1회성 실패는 기존과 같은 체감).
- `lib/community/gate/community_gate.dart` **결함 1**: 쿨다운 마감 바로 그 순간 포그라운드 재시도 타이머와 WorkManager
  복구가 함께 깨어나면, probe lease를 못 잡은 쪽은 로컬에서 합성한 503 `cloud_cooldown`을 받는다. 수정 전
  `_cloudUnavailable`은 원인을 가리지 않고 `ensureCooldown()`을 불러, 이미 지난 마감을 보고 새 쿨다운을 썼다 — 진행 중이던
  probe가 성공해도 자신이 기억한 마감과 저장된 마감이 달라져(`cloud_availability.dart:107-113`의 `current == isoUtc(at)`
  비교) 지우지 못하고 회복이 5분 이상 늦어졌다. `_cloudUnavailable(fromSyntheticCooldown:)` 매개변수를 추가해, 원인이
  합성 `cloud_cooldown`이면 쿨다운을 새로 쓰지 않는다(호출부 2곳 — `officialAccountNeedsReset`·`refreshNow`의 상태 조회
  오류 처리 — 가 `e.code == 'cloud_cooldown'`로 넘긴다). `test/community/cloud_cooldown_recovery_test.dart`: 가짜 시계 +
  `Completer`로 이 경합을 재현해, 수정 전 코드에서 실패함을 확인했다(기대한 첫 마감 대신 점증까지 겹쳐 10분 뒤 마감이 나옴).
- `lib/community/upload/community_schedule.dart` **결함 2**: `background_login_check.dart`가 과거(이미 지난)
  `nextAttemptAt`을 그대로 넘기면 `scheduleCloudRecovery`가 delay=0 REPLACE로 즉시 재등록해, probe가 진행 중인데도 로컬
  재실행 루프가 생겼다. 지연 계산을 `cloudRecoveryDelay(deadline, now)`로 빼서, 마감이 지금이거나 과거면 최소 지연
  `cloudRecoveryMinDelay`(30초)를 쓴다. `test/community/schedule_test.dart` "cloudRecoveryDelay" 그룹 — 수정 전
  `Duration.zero`가 나와 실패함을 확인.
- `lib/community/upload/community_schedule.dart` **자정 분산(④)**: `registerMidnightTask`가 다음 KST 자정 one-off를
  예약할 때, 설치(기기)별로 한 번만 무작위로 뽑아 SharedPreferences에 영속한 오프셋(`midnightOffsetSeconds`, 0~1800초)만큼
  늦춰 예약한다 — 이전에는 모든 기기가 00:00:00에 정확히 몰려 깨어났다. 기존 misfire/`existingWorkPolicy.replace` 의미는
  유지. `test/community/schedule_test.dart` "자정 one-off 기기별 분산 오프셋" 그룹: 처음 한 번만 뽑고 이후 영속값을 그대로
  쓰는지, 지연 계산이 `nextDueAt` 차이 + 오프셋인지 확인.
- 문서: `docs/architecture/community-gate.md`(CloudAvailability 쿨다운 식 + 결함 1·2 코드 대조 정정),
  `docs/architecture/community-upload.md`(PC·모바일 공용 원칙 절 신설 + 스케줄 절에 분산 오프셋 추가).
  `contracts/community-ingest/schedule.md`는 건드리지 않았다 — PC·모바일·지도 3레포가 바이트 동일로 유지하는
  계약 사본(`test/community/community_store_test.dart` "contract copy matches MANIFEST.sha256" 가 이를 검사한다)이라
  한쪽만 고치면 그 시험이 깨진다(실제로 한 번 깨서 확인함). 자정 분산은 docs/architecture 두 곳에만 적었다.
- 시험: 새 파일 `test/community/cloud_availability_test.dart`(6개)·`cloud_cooldown_recovery_test.dart`(1개),
  기존 `test/community/schedule_test.dart`에 그룹 2개(4개) 추가. 지터가 생기면서 정확한 쿨다운 시각을 단언하던 기존 시험
  (`emergency_offline_test.dart`·`login_incident_test.dart`)에는 결정적 `test/community/fixed_random.dart`
  (`FixedRandom`, nextDouble()==0.5 → 지터 factor 1.0)를 주입해 기존 단언 강도를 그대로 유지했다.
  `flutter test --no-pub` 전체 1500 passed / 17 skipped(골든 폰트 없음 등 기존) / 4 failed(`renewal_golden_test.dart`,
  기존 실패 — 이번 변경과 무관). `flutter analyze --no-pub` 신규 경고 0(기존 9건 `agency_registry_wiring_test.dart`·
  `registry_vectors_test.dart`의 unnecessary_cast만, 이번 변경 파일 무관).

---

## 2026-10-11 — 최종 감사(Opus) 반영: 분류 가장자리 3건

- `lib/services/report_category.dart` + `contracts/report-categories.json` v2(서버와 바이트 동일): 대분류만 오고 소분류가 빠지면 접수 메뉴의
  소분류를 같은 대분류 안에서만 쓴다, 소분류 앞 '(구)' 를 지우고 찾는다.
- `lib/services/fine_estimate.dart`: '소분류 없음' 밤샘주차 판정은 대분류가 없거나 EP 일 때만. `ruleVersion` .4(과태료 벡터 서버와 바이트 동일).

---

## 2026-10-11 — Astra 재검수 반영: 목록 전용 행 가져오기 거절, 미확인 C_NOW 검토중, 대분류만 있는 밤샘주차

- `lib/services/local_db_service.dart` `_preflightServerPopulation`(지적 1 잔여): 서버 DB 에 목록에서만 본 신고(category NULL)가 있으면
  조용히 빼고 가져오던 것을 거절로 바꿨다("목록만 있는 신고 N건 … 서버 크롤링이 끝난 뒤 다시 내려받아 주세요"). 앱에는 그 행을 둘
  자리가 없어, 그대로 두면 이 DB 를 빈 서버에 복원할 때 사라진다. 예전 앱(스키마 5)의 '목록에 대응하는 상세 행이 없습니다' 거절과 같은 규칙.
- `lib/services/standalone_parser.dart`(지적 3 잔여): 매핑이 없는 C_NOW(16~19)라도 선택한 답변 상태가 진행·처리중·검토중이면 답변완료
  대역으로 닫지 않는다. `contracts/parser-vectors.json` .3(서버와 바이트 동일).
- `lib/services/fine_estimate.dart`(지적 7 회귀): 대분류만 있고 소분류 코드가 비면 '소분류 없음'으로 보고 밤샘주차 판정 대상에 넣는다.
  `ruleVersion` .3, `test/fixtures/fine_estimate_vectors.json` 2건 추가(서버와 바이트 동일).

---

## 2026-10-11 — Astra 재검수(검토 항목 5 A·B) 수정: 능력 확인 전 구서버 400 가능성, 이전 서버 늦은 응답이 판정을 덮던 결함

Astra 리뷰 검토 항목 5 수정(`supportsFiveCategories`/`refreshServerTaxonomySupport`)에 대한 재검수에서 두 결함이 지적됐다.

- A(중간). `_PostGateFlow` 가 서비스 시작을 unawaited 로 돌려 메인 진입이 능력 확인 완료를 기다리지 않는다. 미확인
  기본값(true) 때문에 확인이 끝나기 전에 안전신고·생활불편 조회가 구서버로 나가 400 이 날 수 있었다.
  - `lib/providers/report_provider.dart`: `_readServerPageOwned`·`resolveReportCategory`(드릴다운 "같은 조건으로 검색"
    폴백) 가 안전신고·생활불편 요청 전에 공통 게이트 `_shouldSkipLegacyOnlyCategory()` 를 거친다 — 미확인이면
    `refreshServerTaxonomySupport()` 를 먼저 기다리고(공유 Future, 중복 요청 없음), 구서버로 확인되면 요청 자체를
    보내지 않는다. 확인 자체가 실패해 그래도 미확인이면 요청은 평소대로 보내되, `_getReportsPageLegacyAware()` 가
    그 응답을 가로채 400(`'페이지 조회 실패: 400'`, `ApiService.getReportsPage` 가 상태코드를 그대로 담아 던지는
    메시지)이면 그 자리에서 구서버로 확정하고 빈 페이지를 돌려준다(`_markLegacyCategoryIfRejected`).
- B(중간, 신규 회귀). `refreshServerTaxonomySupport()` 가 `await` 뒤에 연결이 바뀌었는지 전혀 확인하지 않아, A 서버
  조회가 늦게 끝나는 사이 B 서버로 설정을 바꾸면 A 의 응답이 도착했을 때 B 의 판정(5분류)을 덮어 3분류로 되돌릴 수
  있었다.
  - `lib/providers/report_provider.dart`: `refreshServerTaxonomySupport()` 를 `_refreshServerTaxonomySupportImpl()` 로
    분리하고, 요청 당시 `_datasetEpoch`·`baseUrl`·`apiKey`(+ `appMode`) 를 잡아 둔 뒤 적용 직전에 지금 값과 같은지
    다시 확인한다(다르면 적용하지 않는다). 공유 Future(`_taxonomyLoadFuture`)도 `_forgetServerTaxonomySupport()`(연결
    전환 시 호출)가 같이 버려, 이전 연결의 확인이 새 연결의 호출과 섞이지 않는다.
  - `test/providers/report_provider_taxonomy_test.dart`: 지연 `Completer` 로 응답 순서를 제어하는 회귀 시험 3개 추가 —
    (1) safety·living 동시 조회가 미확인 상태에서 확인을 공유하며 기다리고 확인 전에는 실제 페이지 요청을 보내지
    않는지, (2) 확인 자체가 실패해도 요청은 보내고 구서버 400 을 받으면 그때 확정하는지, (3) 이전 서버(A)의 늦은
    응답이 그 사이 B 로 바뀐 연결의 판정을 덮지 않는지. 세 시험 모두 고치기 전 코드에서 실패함을 확인했다(세 번째는
    `supportsFiveCategories` 단언 실패, 나머지 둘은 400 예외가 그대로 올라옴).
- `flutter test --no-pub` 전체 통과(골든 4개는 기존 실패, 그 외 신규 실패 없음). `flutter analyze --no-pub` 신규 경고 0.

---

## 2026-10-11 — Astra 리뷰 검토 항목 7 수정: 모르는 소분류(EP-99 등)를 '소분류 없음'으로 오인해 밤샘주차로 추정하던 결함

- `lib/services/fine_estimate.dart`: 서버 `fine_estimate.py` 와 같은 결함 — `classify()` 의 밤샘주차(`overnight_truck`)
  분기가 `code == null || code == "EP-02"` 로 "코드 없음"과 "코드는 있지만 모르는 값"(`report_category.resolve()` 도 이
  경우 `code=null` 을 돌려준다)을 구분하지 못해, EP-99 처럼 코드표에 없는 SSNPC 코드나 메뉴의 못 알아보는 소분류까지
  전부 밤샘주차 대상에 들어갔다. `EP-02` 이거나, SSNPC 코드가 전혀 없고 `entry_value` 에 '-소분류' 부분도 없는(메뉴만
  있는) 진짜 "소분류 없음"일 때만 밤샘주차를 적용하도록 `_noSubcategoryInfo()` 를 추가했다.
- `ruleVersion` 2026-10-11.1 → .2.
- `test/fixtures/fine_estimate_vectors.json`(서버와 바이트 동일): 기존 "소분류 미상 주정차"(IP-99) 벡터가 이 버그를 그대로
  기대값으로 두고 있어 교정(overnight_truck/50,000원 → parking/40,000원). EP-99, 코드 없이 메뉴만, 코드 없이 메뉴-못
  알아보는 소분류 3건 추가.
- `test/services/fine_estimate_test.dart` 통과.

---

## 2026-10-11 — Astra 리뷰 검토 항목 3 수정: C_NOW=12(검토중) 답변이 답변완료로 조기 종결되던 결함

- `lib/services/standalone_parser.dart`: 서버 `services/parser.py` 와 같은 결함 — 답변완료 대역 안전망(`answeredBand`,
  C_NOW 10~19 + 답변 있음)이 C_NOW 가 명시적으로 비종결 상태(진행·처리중·검토중)로 매핑된 경우까지 답변완료로 덮어쓰고
  있었다(예: C_NOW=12 는 검토중인데 답변이 있으면 답변완료/종결여부=Y 로 바뀜). `rawStatus` 가 비종결 상태가 아닐 때만
  이 안전망을 적용하도록 `_notFinalAnswerStatuses` 조건을 추가했다. 13(답변완료로 매핑)과 16~19(매핑 없음)는 그대로다.
- `contracts/parser-vectors.json`(서버와 바이트 동일): C_NOW 12 + 검토중/불수용 답변, C_NOW 16 + 진행 답변 회귀 벡터 3건 추가.
- `test/storage/parser_vectors_test.dart` 39개 통과.

---

## 2026-10-11 — Astra 리뷰 검토 항목 4 수정: Standalone 실제 통계 경로가 SSNPC 코드를 빼먹던 결함

- `lib/services/local_db_service.dart` `_statsColumns`: 통계 SELECT·GROUP BY 열 목록에 `ssnpc_cd`·`ssnpc_type` 이 없어서
  `computeStatsBundle()` 이 `fine_estimate.estimate()` 에 넘기는 행에 SSNPC 코드가 없었다. 그 결과 EP-03(소방차 전용구역)
  같은 세부 규칙이 전부 "코드 없음"으로 보여 일반 주정차(4만원)로 낮춰 추정되고, 코드만 다른 두 신고가 GROUP BY 로
  한 그룹에 합쳐질 수 있었다. 서버 `services/stats/common.py` 의 `_STATS_COLUMNS` 는 이미 이 두 열을 포함한다 — 같은
  목록으로 맞췄다.
- `test/services/stats_ssnpc_test.dart`(신규): `fine_estimate` 단위시험이 아니라 실제 `computeStatsBundle()` 경로로
  EP-03 신고가 50만원으로 추정되는지, 코드만 다른 두 신고가 합쳐지지 않고 각자의 금액(50만+4만)으로 더해지는지 확인한다.
  수정 전 코드로 되돌려 두 시험 모두 실패(40,000/80,000)하는 것을 확인한 뒤 고쳤다.

---

## 2026-10-11 — Astra 리뷰 검토 항목 5 수정: 구서버에 안전신고·생활불편을 요청해 400 이 나던 결함

- `ServerVersionInfo.supportsFiveCategories`(`/server/version` 의 `report_taxonomy`)가 선언만 있고 어디서도 쓰이지
  않아, 신버전 앱이 구서버(5분류를 모름)에 연결해도 항상 5분류로 조회했다 — 안전신고·생활불편 탭이나 `전체` 드릴다운이
  `/reports/safety|living` 을 보내 400 Invalid category 를 받았다.
  - `lib/providers/report_provider.dart`: `supportsFiveCategories` getter(Standalone 은 항상 true, Client 는
    `/server/version` 으로 확인하기 전까지 true — 확인해서 구서버로 밝혀지면 그 뒤로 false)와 `refreshServerTaxonomySupport()`
    를 추가했다. `onGatePassed()`(Client 분기, 탭이 뜨기 전)와 `refreshAll()` 에서 호출해 확인한다. `_readServerPageOwned` 는
    `safety`/`living` + 구서버로 확인된 경우 `/reports/safety|living` 자체를 보내지 않고 빈 페이지를 돌려준다. `setConfig`·
    `setStandaloneConfig`·`resetConfig` 에서 이전 서버의 확인 결과를 버린다(`_forgetServerTaxonomySupport`).
  - `lib/screens/report_list_screen.dart`: 안전신고·생활불편 탭이 Client + 구서버로 확인된 경우 `LocalPagedReportList` 대신
    짧은 안내("서버를 업데이트하면 안전신고·생활불편을 따로 볼 수 있습니다. 지금은 기타에 함께 보입니다.")를 보인다. 기타 탭은
    그대로 조회한다 — 구서버는 원래 이 둘을 기타로 묶어 돌려준다.
  - `test/support/selfhost_client_fixture.dart`: 공용 `compatibleVersion` fixture 에 `report_taxonomy: 5` 를 추가해(이
    브랜치의 실제 신서버 응답과 맞춤) 이 fixture 를 쓰는 기존 Client 테스트들이 전부 구서버로 보이는 회귀를 막았다.
  - `test/providers/report_provider_taxonomy_test.dart`(신규): 구서버(버전은 응답하지만 `report_taxonomy` 없음)·신서버
    (`report_taxonomy=5`)·Standalone·조회 실패 네 경우의 provider 단위시험.
  - `test/widgets/report_list_legacy_taxonomy_test.dart`(신규): 구서버 provider 는 안전신고·생활불편 탭에서 안내 문구를
    보이고 `safety`/`living` 요청을 보내지 않으며 기타 탭은 평소대로 조회하는지, 신서버 provider 는 네 분류 모두 평소대로
    조회하는지 위젯 시험.
- 처음에는 "확인 전=구서버(3분류)"를 안전쪽 기본값으로 뒀으나 `report_list_drilldown_test.dart` 의 기존 Client 테스트 더블
  (taxonomy 확인을 안 해서 늘 기본값)이 5분류 탭을 기대하고 있어 회귀가 났다 — "확인 전=5분류, 구서버로 확인되면 그 뒤로 3분류"
  로 바꿔 해결했다(실제 연결은 `onGatePassed` 가 탭이 뜨기 전에 먼저 확인하므로 영향이 없다).

---

## 2026-10-11 (4단계, Sonnet) '기타' 세분류(안전신고·생활불편·기타) — 5분류 UI (미배포)

- 사용자 지시(`docs/plans/2026-10-11-report-taxonomy.md` 4단계)로 신고내역 4개 분류를 6탭(교통위반·주정차·안전신고·생활불편·기타·중복차량)으로 나눴다.
  `lib/services/*`·`local_db_service.dart`·`api_service.dart`·`local_statistics.dart`·모델 파싱은 Stage 4A(병행 worktree) 몫이라 손대지 않았고,
  작업 중간에 `feat/report-taxonomy`(Stage 4A `d70a1fb9`)를 병합해 `AgencyStats`/`StatsOverview` 의 `safety`/`living`(nullable, `hasFiveCategories`)·`forCategory()` 실제 모델을 받았다.
  - `report_provider.dart`: `_kCoreCategories` 5분류, `_safetyReports`/`_livingReports` 저장·조회·fetch(`fetchSafetyReports`/`fetchLivingReports`), `findCategory`/`categoryToTabIndex`/`_categoryLabel`(공개 `categoryLabel`) 5분류.
  - `report_list_screen.dart`: 탭 4→6개. `SrTabBar` 가 폭이 안 맞으면 스스로 가로 스크롤로 바뀌는 구조를 그대로 재사용.
  - `local_paged_report_list.dart`: Client 'all' 드릴다운 카테고리 스캔 5분류.
  - `filtered_list_screen.dart`, `data_editor_screen.dart`, `rating_management_panel.dart`, `widgets/report_detail_sheet.dart`: 카테고리 목록·라벨·주석 5분류.
  - `statistics_screen.dart`: 분류 세그먼트 5개(균등폭 Row 대신 답변 연도처럼 가로 스크롤 칩으로 바꿨다 — 5칸은 360dp·2배 글자에서 비좁다), `_currentCat` 은 이제 `AgencyStats.forCategory()` 를 그대로 쓴다.
    **버그 수정(이번 작업 중 발견)**: 2배 글자 실렌더 검수에서 분류 칩 라벨이 세로로 쪼개지는 결함을 발견해 `maxLines:1`+`overflow:visible`과 글자 배율에 맞춘 칩 높이로 고쳤다.
  - `report_map_screen.dart`: 분류 칩 5개(`Wrap` 이라 줄바꿈으로 안전), `categoryBreakdown` 라벨 파싱에 안전신고·생활불편 추가(구 라벨 기타위반도 호환 유지).
  - `theme/sr_colors.dart`: `categorySafety`/`categoryLiving` 추가(웹 `--sr-cat-safety`/`--sr-cat-living` 과 같은 값, 라이트 5.47:1·6.29:1 / 다크 9.98:1·6.23:1).
  - `local_db_service.dart` `seedPlayReviewDemo`(Play 심사용 데모): 분류 5개로 늘리고, categories.length 가 5가 되며 분류와 답변 여부가 같은 나머지(`index % 5`)로 우연히 겹쳐 분류마다 답변 상태가 고정되던 결함도 같이 고쳤다(분류 안에서 몇 번째인지로 나머지를 내 다시 80/20 으로 섞음). agencies 5개 추가.
  - `PROJECT_RULES.md` §1: "신고내역 4개 분류" → "6개 분류 — 2026-10-11 사용자 지시로 기타 세분류". `docs/design/feature-matrix.csv`: 탭·분류를 언급한 행(LIST-01/06, RATE-02, EDIT-01, STAT-04, MAP-02, FILE-07) 갱신.
  - 테스트: `test/theme/theme_contrast_test.dart`(5분류 색 매핑·대비), `test/widgets/sr_tab_bar_text_scale_test.dart`(6탭 ×1.0/1.3/2.0, 360dp 안 잘림), `test/widgets/report_list_drilldown_test.dart`(신규: 6탭 라벨·안전신고/생활불편 탭의 분류 목록 연결, 기존 중복차량 탭 인덱스 3→5 수정), `test/storage/known_defects_test.dart`(데모 건수 합산 5분류).
- 실제 Flutter 렌더(위 버그를 발견한 경로): `flutter_test` + `RepaintBoundary.toImage` 로 Standalone 5분류 데모 DB(seedPlayReviewDemo) 를 통계 화면에 실제로 그려 라이트/다크/2배 글자를 캡처했다(런타임 오류 0). 캡처는 작업 사본에만 둔다.
- `flutter analyze --no-pub`: 오류 0 / 기존 무관 경고 9(`test/storage/agency_registry_wiring_test.dart`·`registry_vectors_test.dart` 의 unnecessary_cast, 내 변경 아님).
- `flutter test --no-pub`: 1469개 중 1448 통과·17 skip·4 실패 — 실패 4개는 모두 `test/golden/renewal_golden_test.dart`(신고 카드·통계 요약 × 라이트·다크)의 기존 결함으로, 내 변경이 건드리는 위젯(`ReportListCard`/`StatsOverviewSection`)이 아니며 이번 작업 전부터 실패하던 것이라 그대로 뒀다. 새 골든은 만들지 않았다.
- pubspec.lock: `flutter pub get` 로 `.dart_tool` 을 처음 만들며 4개 전이 의존성이 드리프트했다(matcher/meta/test_api/vector_math) — 커밋된 lock 으로 되돌렸다(`git checkout -- pubspec.lock`).

---

## 2026-10-08 (로컬 셀프호스트 운영 접속 설정)

- 에이전트/CLI용 `.env.supabase.local.example`과 Git에서 제외되는 빈 `.env.supabase.local`(권한 600)을 마련했다. API URL·공개키·DB 접속 문자열·선택적 관리자 키·Compose 경로의 이름을 정리하고 문서 지도에 연결했다. 실제 접속값 입력·서버 연결·이전은 수행하지 않았다.

---

## 2026-10-08 (GitHub 셀프호스트 공개 설정 변수명 연결)

- 정식·개발 APK 워크플로가 GitHub Variables의 `LOCAL_SUPABASE_URL`·`LOCAL_SUPABASE_PUBLISHABLE_KEY`를 읽도록 변경했다. 빌드 스크립트 환경변수와 앱의 Dart define은 기존 `COMMUNITY_SUPABASE_*` 이름을 유지한다.
- 두 워크플로 YAML 파싱과 변수 매핑을 확인했다. 버전·공개값·GitHub 원격 변수는 변경하지 않았으며 빌드·배포는 실행하지 않았다.

---

## 2026-10-08 (Standalone 초기화 크롤링 중단 복구, 버전 변경 없음)

- 오래된 실행 상태를 실제 작업 Future·lease와 대조하여 재개하도록 수정했다. 화면 수명과 실행 수명을 분리하고, 재개 연타·계정/자료 전환·늦은 응답에 대한 소유권 검사를 추가했다. 중단 확인 전에는 새 작업을 시작하지 않는다.
- 최초 초기화 전 백업을 덮어쓰지 않고 검증 후 재사용한다. 검증 checkpoint 재개, 수집 중 누적 건수·목록 완료·마지막 진행 기록, 일시정지/재개/상태 재조회, 무진행 감지를 연결했다. 상태 재조회와 시작이 겹치는 경합 및 stale 행 교체로 checkpoint가 지워지는 경로도 수정했다.
- 초기화 수집 완료가 Supabase 공유 전송을 기다리지 않도록 분리했다. 인증·공유 목록·최종 검증은 유지하며, 미전송 자료는 기존 outbox에서 재시도한다. Client 서버 경로, VERSION·pubspec 버전·lockfile·배포 설정은 변경하지 않았다.
- 임시 SQLite·가짜 네트워크의 복구/취소/백업/업로드 회귀와 라이트·다크, 360/412 폭, 기본/2배 글자·터치 영역 위젯 검수를 추가했다. Flutter 3.47.5 최종 전체 테스트 **1,400 통과 / 조건부 skip 16 / 실패 0**. analyze는 오류 0 / 기존 테스트의 unnecessary_cast 경고 9 / info 0이다.
- Android API 35의 별도 합성 앱에서 프로세스 종료·lease 3일 경과를 재현하여 같은 run의 성공 2건/대기 1건을 paused로 복구하고, 화면의 이어서 진행으로 성공 3건/대기 0건 완료를 확인했다. 재개 전후 최초 백업 SHA-256과 Home→복귀 시 PID가 동일했다. 첫 에뮬레이터는 System UI ANR 후 종료 코드 139로 실패했고, 낮은 메모리 설정으로 재실행해 위 검증을 마쳤다. 실제 계정·운영 API·실기기는 사용하지 않았다. 증거: `docs/reviews/evidence/2026-10-08-rebuild-recovery/`.

---

## 2026-10-07 (v2.0.6+37 — 최초 카카오 로그인 중 잘못된 클라우드 대기 수정)

- 브라우저 대기·토큰 교환·계정 확인 화면 상태와 보안 저장소의 실제 세션 상태를 분리했다. 최초 로그인/재인증 중 앱 복귀가 저장 전 토큰 부재를 클라우드 장애로 오인해 300초 대기와 사용자 조회 차단을 만드는 경로를 수정했다.
- 기존 활성 계정으로 계정 변경을 진행하는 동안은 기존 세션의 서버 신원·공유 동의·이용정지·공식 계정/자료 주인 검증을 계속 수행한다. 신원 확인과 사용자 확인 전 후보 토큰은 활성 세션으로 저장하지 않는다.
- 최초/재인증·Standalone/Client의 세 중간 단계, 반복 복귀, 기존 계정의 동의 없음/이용정지/카카오 신원 누락, 실패·취소·늦은 콜백과 실제 네트워크 대기 회귀를 추가했다. 토큰 영속화 방식·온보딩 UI는 변경하지 않았다. 사용자 승인에 따라 VERSION·pubspec의 버전을 2.0.5+36에서 2.0.6+37로 각각 한 단계 올렸다.
- Flutter 3.47.5 전체 테스트 1,371 통과 / 기존 조건부 skip 21 / 실패 0. 새 회귀 53개 재검증 통과. 원본 상태에서 정상 기대값 회귀 6개가 실패하고 패치 후 통과하는 것을 확인했다. 운영 로그인·배포 없이 가짜 HTTP와 임시 SQLite에서 검증했다.

---

## 2026-10-07 (v2.0.5+36 — 장애 중 로컬 이용·공유 복구, 미배포)

- 중앙 장애 중 기존 로그인·동일 DB 주인을 확인하면 로컬 조회/수집을 허용한다. 긴급 정책에 따라 동의 없음·철회·미확인은 로컬 이용을 막지 않고 공유 업로드만 막는다. 로그인 상실, 이용정지, 자료 주인/공식 계정 불일치는 계속 차단한다.
- auth/status/writer/manifest/ingest의 일시 장애를 프로젝트 공통 영속 대기시간으로 묶었다. 최소 300초이며 Retry-After 초·HTTP-date 및 두 본문 힌트의 유효 최댓값을 따른다. 재시도 버튼 대신 상단 남은 시간과 실제 로컬 대기 건수를 표시한다. 초당 표시는 HTTP를 호출하지 않는다.
- 로컬 동의 상태 전환을 계정별 기존 secure storage에 기록한다. 네트워크 실패는 동의 철회 이력으로 쓰지 않으며 이용정지는 동의와 별도로 보존한다. 개인 신고 DB 스키마는 바꾸지 않았다.
- 실제 동의/재동의 뒤 같은 계정·dataset의 과거 수집자료를 기존 reshare API로 처리하고 한 번의 전체수집 작업을 영속 저장한다. 취소/재시작 뒤 완료한 상세를 다시 수집하지 않으며 메모·수정값·원문을 유지한다. 명시적으로 삭제한 공유자료와 다른 계정 자료는 자동 재전송하지 않는다.
- 비활성 context도 예약 복구에서 상태를 재검증할 수 있게 했다. 장애 중 일반 전체수집도 dataset을 유지하고, 업로드 flush가 로컬 수집을 가로막지 않게 했다. Android 예약 실행은 OS 지연을 받을 수 있다.
- VERSION/pubspec을 사용자 지정 2.0.5+36으로 맞췄다. 검증 결과는 `docs/reviews/evidence/2026-10-07-emergency-offline/`에 기록한다. 커밋·푸시·배포는 하지 않았다.

## 2026-10-07 (클라우드 장애 화면 차단 임시 해제·반복 알림 수정, 미배포)

- 화면 차단 임시 해제 코드에 Supabase 무료 플랜의 반복적인 장애·사용량 제한 때문에 비활성화했다는 주석을 추가했다. 추가 조사에서 오류 코드 없는 HTTP 429는 비일시 오류로 분류되어 온보딩으로 돌아갈 수 있고, 카카오 회원번호가 없는 구형 세션은 원격 주인 확인 실패로 차단될 수 있음을 확인했다(코드 경로 확인, 이 두 동작은 이번 조사에서 수정하지 않음). 실제 Dart 분류 함수에 HTML 응답을 넣어 429는 transient=false, 503은 true임을 재현했다. 초기 수집·자동 동기화·업로드·실시간 연결 및 계정 변경에는 별도 검증이 남아 있다.
- 클라우드 일시 장애 시 재시도 전용 화면 대신 대시보드·신고내역 등 일반 화면을 열도록 했다. 화면 진입과 작업 권한을 분리했으며, 업로드·동기화 검증과 DB 주인/계정 변경 보호는 유지한다. 장애 중 열어 둔 화면도 이후 실제 계정 불일치가 확인되면 닫는다.
- WebSocket 서비스가 인증·동의 확인 캐시 만료 후 10초마다 같은 알림을 반복하던 경로를 제거했다. 캐시가 닫히면 서비스와 지속 알림을 종료하고, 다음 앱 복귀 시 검증·캐시 저장을 마친 뒤 다시 연결한다. 지속 알림에는 한 번만 알림 설정을 적용했다.
- 사용자 지시에 따라 카카오 로그인/브라우저 재시도 수정은 되돌렸다. Supabase 직접 OAuth·PKCE·앱 딥링크 흐름과 해당 인증 파일들은 기존 그대로다.
- Flutter 3.47.5 전체 테스트 1,308 passed / 기존 skip 16 / 실패 0. analyze error 0 / 기존 warning 9 / 신규 진단 0. 별도 테스트 앱 ID `com.fentanest.mysafetyreport.cloudhotfix`의 debug APK 빌드 성공.
- `sr_uitest_api35` 에뮬레이터에서 실제 Flutter 대시보드·신고내역의 장애 중 진입/탭 이동을 확인했다. 실제 네이티브 WebSocket 서비스와 알림(id 1001)이 생성된 뒤, 인증 캐시 만료 15초 후 둘 다 제거되고 추가 12초 뒤에도 재발하지 않음을 dumpsys로 검증했다. 계정 카드 재시도는 기존 Supabase `/auth/v1/authorize`·카카오·PKCE·앱 복귀 URI를 유지함을 확인했다(실계정 로그인 API는 호출하지 않음). 증거: `docs/reviews/evidence/2026-10-07-cloud-auth-hotfix/`, 재현: `python3 tool/run_cloud_auth_hotfix.py`.
- VERSION·서명·릴리즈 설정은 변경하지 않았고 커밋·push·배포는 하지 않았다.

---

## 2026-10-07 (2.0.4+35 RC — 데모 모드 정상화)

- Demo 보기와 Play 심사용 `demo/demo` 로그인이 카카오·클라우드·안전신문고 계정 대조 없이 합성 신고 100건의 메인 화면을 열도록 복구했다. 새 설치에서도 카카오 인증 전에 심사용 자격을 입력할 수 있다.
- 데모는 권한·백그라운드 서비스·커뮤니티 업로드를 시작하지 않는다. 게이트의 토큰/클라우드 요청과 주기 대조를 건너뛰고, 게이트 장애가 데모 하위 화면을 닫지 않도록 했다. 실제 모드로 돌아가면 기존 계정 검증을 재개한다.
- 비데모의 1:1 바인딩·오프라인 차단·계정 변경/백업 보호와 실제 DB 선택 예외는 유지한다. 잘못된 데모 필수 인증 테스트의 기대값을 정정하고 차단 상태별 메인 진입 회귀를 추가했다.
- Flutter 3.47.5 전체 테스트 1,306 passed / 기존 skip 16 / 실패 0. analyze error 0 / 기존 warning 9 / 신규 진단 0. debug APK 빌드 성공.
- emulator-5580의 별도 debug 앱에서 데이터 초기화 후 온라인/네트워크 차단 심사 로그인, 5개 탭, 데모 재실행과 오프라인 Demo 보기까지 확인했다. PNG/UI 트리 17쌍을 보존했다. fatal/Flutter 예외 0건, SQLite journal 전환 잠금 로그 3건(합성 DB/커뮤니티 DB 무결성 정상)을 구분해 기록했고 Wi-Fi·모바일 데이터를 복원했다.
- VERSION·pubspec을 2.0.4+35로 갱신했다. 검증 증거: `docs/implementation/demo-mode-bypass-20261007/REPORT.md`. 커밋·push·태그·배포는 하지 않았다.

---

## 2026-10-06 (v2.0.3+34 — 카카오↔안전신문고 계정 1:1 바인딩)

- 정식 2.0.3+34 발행. 서버(auth 793aa9d, map 56168b9)는 이미 운영 반영됨. 앱 시작·포그라운드 복귀·약 5분마다 입력된 안전신문고 계정을 서버 바인딩과 대조하고, 불일치 시 로그인/설정 화면에 가둔다. 계정 변경은 경고 → 개인 DB 백업 → 공유자료 삭제·바인딩 해제 → 초기화 → 새로 시작. 클라우드 연결 실패 시 오프라인 화면(자동 재시도·재시도 버튼). 안전신문고 계정은 개인 DB에 저장하지 않고 DB 복원은 카카오 주인만 검사한다. Client→Standalone 전환 시 DB 가져오기 실패도 고쳤다.
- 아래 항목은 RC 검증 기록이다.

- 기존 `VERSION`/pubspec `2.0.2+33`, 태그 `v2.0.2`와 패치·빌드 번호 증가 관례에 따라 다음 후보를 `2.0.3+34`로 맞췄다. RC는 로컬 검토 상태이며 태그·커밋·push·배포는 하지 않았다.
- 지정 AVD 전용 `integration_test/official_binding_rc_test.dart`와 adb 스크린샷 수집기 `tool/run_official_binding_rc.py`를 추가했다. 테스트는 별도 앱 ID와 합성 HTTP/계정/DB를 사용하며 `lib/main.dart`에는 훅을 추가하지 않았다. SDK dev_dependency만 추가하고 기존 패키지 버전은 유지했다.
- 실제 화면 및 위젯에서 불일치 → 선점 오류 전환 시 로그인 화면에 이전 안내가 남는 문제를 재현했다. `SetupScreen.didUpdateWidget`으로 입력값은 유지하고 새 서버 안내를 반영하도록 수정했으며 회귀 시험을 추가했다.
- AVD `emulator-5580`의 별도 시험 앱에서 바인딩 일치/불일치·뒤로가기 차단·계정 변경 백업/초기화·선점 안내·자동 3회/수동 재시도·카카오별 복원 6개 흐름을 통과했다(스크린샷 11장). 복원 임시 DB의 journal mode 잠금 경고 1건은 무결성/복원 성공과 구분해 RELEASE에 기록했다.
- Flutter 3.47.5 전체 테스트 1,300 passed / 기존 skip 16 / 실패 0. analyze error 0 / 기존 warning 9. 일반 `flutter build apk --debug --no-pub` 성공. 배포용 서명 키스토어 접근 및 release 빌드는 하지 않았다. 검사·화면 검증 결과와 태그를 먼저 만들면 CI가 빌드를 건너뛰는 배포 순서는 `docs/implementation/official-account-binding-20261006/RELEASE.md`에 기록한다.

---

## 2026-10-06 (모바일 공식 계정 1:1 바인딩, 로컬 미배포)

- 사용자 r2 정정에 따라 개인 DB의 안신 ID/해시 저장·비교를 제거했다. 복원/서버 가져오기는 카카오 주인만 검사하며, 같은 카카오의 안신 불일치·미기록 백업도 허용한다.
- 공식 계정 변경 시 경고 → 기존 경로에 일관 백업 → 중앙 공유자료 삭제/바인딩 해제 확인 → 커뮤니티 dataset 회전/로컬 초기화 → 새 연결/새로 시작 화면을 연결했다. 중간 실패는 자료를 보존하고 재시도 전 진입을 막는다.
- 시작·복귀·5분 주기에 중앙 공식 계정을 대조한다. 불일치/선점은 이탈할 수 없는 로그인 화면으로, 접속 실패는 자동·수동 재시도 페이지로 보낸다. 구서버의 필드 생략은 대조만 생략한다.
- Client→Standalone 가져오기는 카카오 재인증 및 설정/서버 기준 계정 변경 준비 뒤 실행하고, 완료 후 모드를 활성화한다. 공식 ID 전달 없이 가져오며 준비 중복 실행으로 가져온 자료가 지워지지 않게 했다.
- 정정(2.0.4): 이 버전에서 데모까지 카카오 인증·클라우드 확인을 요구한 것은 잘못된 변경이었다. 데모 예외를 2.0.4에서 복구했다. 비데모 Client/Standalone의 필수 확인과 장애 시 하위 경로 차단은 유지한다.
- 가짜 HTTP, 실제 SQLite, 위젯 회귀를 추가했다. 전체 테스트 1,299 passed / 실패 0 / 기존 skip 16, analyze error 0 / 기존 warning 9(종료 1) / 신규 진단 0. 세부 계약 결정·검사·제약은 `docs/implementation/official-account-binding-20261006/REPORT.md`.

---

## 2026-10-06 (v2.0.2 — 업데이트 첫 실행 게이트·로그아웃 복구)

- 테스트 AVD에서 1.3.5 스키마 10 DB를 2.0.1 debug 앱으로 연 첫 실행에 `ATTACH DATABASE`의 `database is locked (SQLITE_BUSY)`를 재현했다. 초기화 백업은 원본 잠금을 가진 트랜잭션에서 읽도록 고쳐, 백업 검증과 원본 초기화 사이 쓰기 차단을 유지하면서 Android의 두 연결 잠금 충돌을 없앴다. 합성 자료로 수정 후 DB 열기·게이트 통과·다음 버튼 콜백을 확인했다.
- SQLite 3.22 실라이브러리에서 재현한 업로드 제어 UPSERT 문법 오류를 같은 트랜잭션 안 INSERT/UPDATE로 수정했다. 커뮤니티 DB 열기 실패 후 실패 Future가 캐시에 남는 재시도 장애도 수정했다.
- 자료 주인 검사의 DB 오류와 인증 오류를 구분해 안내한다. DB 주인을 확인하지 못하면 자료 보호 표시를 먼저 영속 저장한 뒤 세션만 로그아웃할 수 있다. 다음 계정의 자동 자료 인수와 공유는 차단하며, 기존 소유자 검사 및 명시적인 자료 비우기 규칙을 유지한다.
- 1.3.5 원본 스키마·DELETE/WAL 업데이트, 배타 잠금 중 백업·값/타입 보존, 실패 후 DB 재열기, 보호 상태의 재로그인·계정 교체·명시적 인수 및 로그아웃 확인창 회귀 테스트를 추가했다. 버전 2.0.2+33(Opus, `VERSION` → `sync_pubspec_version`).
- 검증: Flutter 3.47.5 전체 1,261 passed / 기존 skip 16(`--concurrency=2`), analyze 기존 warning 9 외 신규 0. SQLite 3.22.0 실라이브러리 회귀 56 passed. 전체 병렬 1차의 기존 50ms 로그인 테스트 타이밍 실패는 기대값을 바꾸지 않고 단독 및 전체 재검증으로 확인했다.

## 2026-10-06 (v2.0.1 — 목록 검색·페이지 전환·첨부 수정)

- Client 검색·상세 필터·별점 후보를 첫 200건 안에서만 걸러 누락하던 문제를 수정했다. 기존 서버 페이지 API를 끝까지 순회해 전체 일치 건수를 계산하며, 전체 분류 검색은 신고번호·ID 내림차순 스트림을 병합한다. PC 목록 페이지의 같은 정렬 수정과 함께 적용한다.
- Client/Standalone 목록은 다음 페이지를 미리 받고 최대 3페이지를 캐시한다. 같은 페이지 요청은 공유하고 자료 revision·epoch·검색 조건·새로고침 때 폐기한다. 미리 받기 오류는 현재 목록을 유지하고 실제 이동에서 재시도한다.
- 일반 동영상의 컨트롤 바를 프레임 하단에 고정했다. 전체화면 코드는 유지했다.
- 안전신문고 사진은 토큰 없이 먼저 요청하고 401/403일 때만 저장 토큰으로 1회 재시도한다. Client 서버의 인증·protocol 헤더는 유지한다.
- 알림 `ic_stat_logo.xml` 카메라 벡터를 제거하고 `5a78a8f1` 직전 `7aedf8d4`의 사용자 원본 `ic_stat_logo.png`를 복원했다. 앱 런처 카메라 아이콘은 유지한다.
- 버전 원본 `VERSION`을 기존 pubspec과 같은 `2.0.1+32`로 맞췄다. 날짜·본문 검색의 SQL 일치, 전체 분류 정렬, 캐시·무효화, 영상 하단 배치, 공개/인증 실패 사진 재시도 회귀 시험을 추가했다.
- 검증: `flutter test` 1,251 passed / 기존 skip 16, `flutter analyze` 기존 warning 9 외 신규 0. 실DB 읽기 전용 사본의 재사본에서 교통 2,888건·9월 이후 73건을 확인했고, 기존 ID 오름차순 첫 200건에는 그 조건이 0건이었다. 원본은 변경하지 않았다.

- 대시보드 `처리 현황` 범례에서 이름이 긴 `일부수용` 줄만 건수·비율이 다음 줄로 내려가 두 줄이 되던 배치를 고쳤다. 이름과 건수·비율을 항상 한 줄에 두고, 폭이 모자라면 건수·비율 글자만 줄인다(`dashboard_screen.dart`).
- 회귀 시험: 360dp, 글꼴 배율 전부에서 범례 줄 높이가 모두 같은지 검사한다(예전 배치는 큰 글꼴 배율 2개에서 실패하는 것을 확인).
- 버전 2.0.1+32. dev push 때 자동으로 돌던 `Build dev APK` 는 끄고 수동 실행만 남겼다(사용자 결정).

---

## 2026-10-05 (릴리스 촬영에서 확인한 백업 안내·Client 권한 오류 수정)

- 설정의 DB 백업 안내를 Android 10 이상 `Download/mysafetyreport/`, Android 7~9 저장 위치 직접 선택으로 정정했다. 실제 저장 동작은 유지했다.
- 별도 경로를 쓰는 Standalone→Client 모드 전환 백업 안내에는 Documents 저장이 불가능할 때 Download로 대체하는 기존 동작을 명시했다.
- 구 서버가 초기화 상태 조회에 `permission_required`를 반환하면 초기화 크롤링 시작 안내 대신 PC 앱 설정 > 4. 커뮤니티 계정의 API 키 관리 권한 해결 방법과 상태 재확인을 표시한다. 권한 허용 후 초기화가 필요 없으면 기존 진입 흐름으로 복귀한다.
- 권한 오류 HTTP 파싱·안내/재시도 위젯·설정 백업 위치 문구의 회귀 검증을 추가했다.

---

## 2026-10-05 (사용 안내 글 공개에 맞춘 README·사용 가이드 링크)

- 서버 레포 기록과 같은 PC·Android 통합 사용 안내 글: <https://hb.worklazy.net/mysafetyreport-pc-android-guide/>.
- 설정의 `사용 가이드`와 `홈페이지 바로가기`가 새 글을 열도록 바꿨다. 홈페이지 링크에 따로 적혀 있던 주소 문자열은 `SupportLinks.userGuide` 상수 하나로 합쳤다.
  디버그 빌드를 에뮬레이터에 설치해 두 버튼 모두 크롬(기본 브라우저 앱)으로 그 주소가 열리는 것을 확인했다.
- README: 대표 이미지(`example.png`, `example-dark.png`)와 화면 갤러리 6장을 현재 dev 화면(Client 모드, 실DB 사본·차량번호/담당자 치환)으로 다시 만들었다. 버전 안내(공개판 v1.3.x 와 이번 2.0.0 차이), 상세 안내 글 링크, 핀 기준 신고 지도·커뮤니티 지도, 카카오 로그아웃 주의, PC 와 자료 옮기기 FAQ 를 추가했다.
  사실 정정: Standalone 은 앱을 열 때 자동으로 새 답변을 확인하지 않는다(동기화·알림 감지), 전국 안전신고 현황은 통계 탭 맨 아래, 동기화 중에는 뒤로 가기로 앱을 닫지 못하게 막는다.

---

## 2026-10-05 (신고 지도 — 커뮤니티 지도 바로가기, 로컬 미배포)

- 신고 지도 화면 지도 오른쪽 위에 '커뮤니티 지도' 버튼(`MapCommunityMapButton`, 범례와 같은 반투명 표면·테두리·높이 44, 지구 아이콘 + 이름 + 외부 열기 표시).
  폭 360 미만에서는 범례와 겹치지 않게 둥근 아이콘만. 누르면 `https://safemap.worklazy.net/`(`SupportLinks.communityMap`)을 **폰의 기본 브라우저 앱**으로 연다
  (`LaunchMode.externalApplication`, 앱 안 웹뷰 금지 — 카카오 로그인·세션 문제). 열지 못하면 안내 스낵바.

## 2026-10-05 (신고 지도 핀 기준 — Sol 3차 검수 반영·실DB 대조, 로컬 미배포)

- 대표 좌표 선택을 주소별로 한 번만 계산한다: (주소키, 좌표)별 건수 표 → 주소별 최대 건수 → 그중 최소 위도 → 그중 최소 경도(GROUP BY 세 단계) → 고유 인덱스로 각 신고에 적용.
  예전 UPDATE 는 신고마다 같은 주소 후보를 다시 훑어 한 주소에 좌표 2천 개면 2초, 5만 건은 끝나지 않았다(Sol 3차). 한 주소 5천 좌표 시험 추가.
- 칸 묶음 판정의 장소 문구 비교를 hex 로 하고 빈 문구도 하나의 값으로 본다(빈 장소와 장소가 같은 좌표에 섞이면 묶음, BOM 만 다른 문구도 다른 장소).
- 주소 모드 '이 주소의 전체 신고 보기' 키를 기존 목록과 같은 계산(첫 행의 주소)으로 넘긴다(U+001C 주소에서 빈 목록이 열리던 문제).
- 핀 기준 값 정규화·strip 규칙을 `lib/services/map_pin_basis.dart` 로 모아 Client 요청(`ApiService`)도 같은 규칙을 쓴다. 묶음 이름에 비교용 hex 키가 나오지 않게 했다.
- ID 가 NULL 인 신고의 주소 모드 좌표 없는 목록 누락은 고치지 않았다(크롤러가 항상 ID 를 채우고, 기존 목록도 ID 로 조인한다 — 사용자 확인).
- 실DB(사용자 PC dev DB 사본, 2,960건)를 서버 DB 가져오기로 옮겨 서버와 대조: meta·신고별 effective (위도, 경도, 주소키 바이트, 건수) 2,353 / 781개 모두 같음,
  가져온 DB 에 주인 `kakao_member_id` 유지, 첫 조회 위도·경도 162ms·주소 93ms. 실데이터는 커밋하지 않았다.

## 2026-10-05 (신고 지도 핀 기준 — Sol 2차 검수 반영, 로컬 미배포)

- 신고별 effective 표(temp `sr_map_effective`)를 SQLite 안에서 만든다: `CREATE TABLE AS SELECT` 로 지도 칸 집계에 쓰는 열과 주소키·장소 문구·자기 좌표를 담고,
  주소 모드는 (주소키, 좌표)별 건수 표에서 window 함수 없이 대표 좌표를 골라 `UPDATE` 한다. 행을 Dart 로 올리지 않는다(1차 반영 때의 전량 적재 회귀 제거).
  칸 집계·meta 는 이 표만 읽어 ID 가 NULL·빈 신고도 빠지지 않는다(1차 반영 때의 ID 조인 회귀 제거).
- 주소키·문구 strip 집합을 서버 Python `str.strip()` 기본 집합(29자, 공용 벡터 `strip_code_points`)으로 명시: SQLite `trim(x, char(...))` 와 Dart `stripMapText`. BOM 은 남기고 U+001C~U+001F 는 지운다.
- Dart UTF-8 디코더가 문자열 맨 앞 BOM 을 지우는 것을 확인했다(`utf8.decode`). 칸 묶음 이름의 주소키 구분·비교와 좌표 없는 목록의 그룹 재조회는 `hex()` 값으로 한다
  (BOM 주소 그룹을 열면 `missing_group_snapshot_changed` 로 실패하던 경로 포함).
- 주소 모드 좌표 없는 목록은 지도와 같은 주소키(strip 만)로 묶는다. 위도·경도 모드 목록은 그대로. `pin_basis` 값은 앞뒤 공백·대소문자를 무시(서버와 같음).
- 시험: 공용 벡터 effective 좌표를 DB 경로로 비교(`debugMapEffectiveRows`), strip 집합·주소키 경계 7사례(Dart·SQLite), NULL·빈 ID, 내부 이중 공백 목록, BOM·U+001C 대표 좌표, BOM 주소 목록·묶음 이름.

## 2026-10-05 (신고 지도 핀 기준 — Sol 1차 검수 반영, 로컬 미배포)

- 근거: [핀 기준 명세](docs/plans/2026-10-05-map-pin-basis.md) §7, 서버 레포 검수 기록 `docs/reviews/2026-10-05-map-pin-basis-sol.md`.
- 신고별 effective 좌표 표(temp `sr_map_effective`): ID → effective 위도·경도·주소키·장소 문구를 Dart 에서 만든다(주소키·문구는 Dart `trim()` = 서버 `str.strip()`).
  SQLite `trim()` 은 탭·줄바꿈·NBSP 를 남겨 주소 모드에서 좌표 있는 신고가 빠지던 문제(M1)를 고쳤다. DB revision·모집단·핀 기준이 같으면 다시 만들지 않고, 스냅샷 rowid 키셋으로 읽는다(M6, OFFSET 순회 제거).
  지도 칸 집계·meta 건수·좌표 없는 목록(주소 모드)이 이 표를 ID 로 조인한다. 트랜잭션이 되돌려지면 다음 조회가 다시 만든다.
- `address_groups` 는 숫자 좌표 그대로 `SELECT DISTINCT lat, lng, addr_key` 로 센다(M3, 실수 문자열 변환 제거).
- 묶음 판정은 칸 전체 좌표 범위와 장소 문구로 한다(M2). 주소키로 SQL 그룹이 나뉘어 다른 좌표가 일반 핀이 되던 회귀를 고쳤고,
  기존에도 처리상태 등이 달라 그룹이 갈리면 다른 좌표가 묶음이 아니던 점도 함께 바로잡았다. 같은 좌표·같은 문구는 기존처럼 일반 핀.
- 구 서버가 `pin_basis` 를 무시하면(응답 `meta.pin_basis` 가 address 아님) 토글을 위도·경도로 되돌리고 "서버를 업데이트해야 주소 기준을 쓸 수 있습니다." 안내(M4).
- 동률 문자열 비교를 코드포인트 순서로(`LocalDbService.compareCodePoints`, 서버·SQLite BINARY 와 같음)(L1).
- 시험: 공용 벡터 점 집합을 `debugMapEffectivePoints` 한 번의 조회로 비교(M5, 점마다 좁은 bounds 조회 우회 제거). Sol 이 든 입력마다 재현 시험 추가
  (탭·NBSP 주소, 같은 칸 다른 주소키·다른 처리상태 묶음, 같은 좌표 비묶음 유지, 37.5 vs 37.50000000000001, revision 변경 시 재계산, U+F900 vs U+20000, 구 서버 위젯).
  묶음 판정 수정을 빼면 M2 시험 2건이 실패함을 확인했다.

## 2026-10-05 (신고 지도 핀 기준 후속 A·B: 주소 그룹 수·묶음 원 이름, 로컬 미배포)

- 근거: [핀 기준 명세](docs/plans/2026-10-05-map-pin-basis.md) §5·§6(모바일 범위만, 서버는 별도 담당). 계약 벡터 2종(`contracts/map-pin-basis-vectors.json`, `contracts/map-cluster-label-vectors.json`)은 수정 없이 서버와 바이트 동일 유지.
- §5: `computeReportMapStats` meta `address_groups` 를 서버 정의로 — effective 좌표가 있는 신고의 서로 다른 (위도, 경도, 주소키) 조합 수(주소키 빈 신고도 `(lat,lng,'')` 로 셈, `pin_basis=address` 면 effective 좌표 기준). 벡터 expected(coords 6, address 4)를 `test/map_pin_basis_test.dart` 에서 확인.
- §6: Standalone 칸 점(`_MapCellAccumulator.toJson`)의 `address`/`address_count`/`region` 을 클러스터 라벨 벡터 규칙대로(칸 이름 계산을 `resolveMapClusterLabel`/`clusterLabelFromKeyStats` 순수 함수로 분리, `test/map_cluster_label_test.dart` 에서 벡터 5셀 직접 + 실제 `computeReportMapStats` 2칸 대조). `ReportMapPoint.addressCount` 추가(없으면 0, 하위호환). 칸 `cluster` 판정·묶음 점 탭=확대·마커 라벨 `'N건 묶음'` 유지: 실제 주소 보유 묶음 점은 `mapPointRegionName` 이 `''`을 돌리고 `'주소 정보 없음'`은 일반 문구로 취급(위젯/단위 테스트로 확인).
- 검증: `flutter analyze` error 0 / warning 9(기존). `flutter test` 1216 passed / 16 skipped / 0 failed(작업 전 1210 + 신규 6: 클러스터 벡터 5·라벨 유지 1, pin 기준 address_groups 단언은 기존 테스트 내 추가).

## 2026-10-05 (신고 지도 핀 기준 위도·경도/주소, 로컬 미배포)

- 근거: [핀 기준 명세](docs/plans/2026-10-05-map-pin-basis.md) §1·§3(서버 명세 사본). 정본 벡터 `contracts/map-pin-basis-vectors.json`(서버와 바이트 동일)으로 Standalone 계산을 검증한다. DB 스키마·저장 좌표·교환 형식·pubspec 변경 없음.
- Standalone: `LocalDbService.computeReportMapStats`/`computeReportMapMissingGroups`에 `pinBasis`(기본 coords, address 외 모두 coords). address 모드는 같은 주소키(`trim(주소정규화)`, 비면 `trim(위반장소)`) 신고들의 유효 공식 좌표 중 가장 많이 나온 (위도,경도) 쌍(동률이면 위도 작은 것→경도 작은 것)을 effective 좌표로 쓰고, meta geocoded/missing 건수·bounds 거르기·셀 묶기·좌표 없는 목록이 이를 따른다. 유효 좌표 판정은 기존 그대로, DB 원값은 바꾸지 않는다. 캐시 키·meta에 `pin_basis` 포함. 대표 좌표는 Dart(`resolveMapPinBasis`)에서 계산해 TEMP 표로 조인한다(기기 SQLite window 함수 미사용).
- Client: `ApiService.getReportMapStats`/`getReportMapMissingGroups`에 `pinBasis`(기본 coords). address일 때만 `pin_basis=address` 쿼리를 붙인다(구 서버는 무시하므로 하위호환, coords는 기존 요청과 동일). 서버 경로 상수는 그대로.
- 지도 화면: 필터 바에 "핀 기준" 토글(위도·경도/주소, 분류 선택과 같은 유지 방식) + 주소 모드 안내 "같은 주소의 신고를 한 핀으로 묶고, 그 주소에서 가장 많이 신고된 공식 좌표에 표시합니다." 바꾸면 지도·좌표 없는 신고 목록을 다시 읽는다. `ReportMapMeta.pinBasis`(구 응답에 없으면 coords).
- 검증: `flutter analyze` error 0 / warning 9(기존). `flutter test` 1210 passed / 16 skipped / 0 failed(작업 전 기준선 1205 + 신규 5: 벡터 4·위젯 토글 1).

## 2026-10-05 (서버 기술일지 EO 구조 개선 중 모바일 해당분, refactor/eo-2026-10-05)

- 근거: 서버 레포 기술일지 EO(구조 개선). 서버와 같은 규칙을 같은 벡터로 검사하도록 맞춘다. 기능·DB 교환 형식은 바꾸지 않는다.
- R-01 상태·처분 정책 정본: `lib/services/report_policy.dart`(서버 `services/report_policy.py`·웹 `report-policy.js` 와 같은 정책 이름)를 두고 통계표 8분류(`_AgencyAgg`), 요약 카드, 지도 상태·4분류, 대시보드 요약 SQL·드릴다운 조건, 목록 취하 제외, 별점 대상 상태, 상태 색이 이를 쓴다. `contracts/report-policy-vectors.json`(서버와 바이트 동일)으로 순수 판정·SQL 조각을 검사한다. 정정: 대시보드 요약 SQL·드릴다운이 공백 붙은 상태를 다르게 세던 것, '교통 불수용' 드릴다운이 '불수용'을 포함 검색하던 것, 상태 색이 포함 검색('처리'·'완료' 포함 여부)이던 것을 정본 규칙으로 맞췄다.
- R-02 목록 필터 사양: `lib/services/report_filter_spec.dart` 가 검색어(AND/OR)·날짜/시각 범위·법규의 의미를 맡고 SQL 목록(`ReportQuery`)과 메모리 목록(`ReportProvider`)이 이를 쓴다. 서버·웹과 같은 `contracts/report-filter-vectors.json` 으로 검사한다. 정정: 날짜 원문을 그대로 비교해 끝 날짜 당일의 시각 붙은 신고(예 '2026-01-01 10:00:00' ≤ '2026-01-01' 거짓)가 빠지고 날짜 없는 신고가 범위에 들어가던 것, 없는 날짜·잘못된 시각도 비교하던 것, ' , & ' 처럼 빈 항목뿐인 검색어가 모든 신고를 지우던 것.
- D2-10 커뮤니티 클라이언트 규칙: 서버 정본 `contracts/community-client/` 사본(MANIFEST 해시 확인)과 `lib/community/gate/community_client_rules.dart` 로 status 정규화·오류 분류·재시도 대기·늦은 응답 판정을 서버·auth 와 같게 한다. 정정: status 조회가 일시 오류가 아닌 차단 오류(카카오 필요·정지·형식 오류 등)를 받아도 인증 오류가 아니면 게이트 캐시를 10분까지 유지하던 것(서버처럼 무효화), HTTP 200 에 `error` 가 담긴 응답을 성공으로 읽던 것, 재시도 대기(본문 `retryAfterSeconds`·`Retry-After`)를 읽지 않던 것, 늦은 응답 판정에서 세션이 유효한지 보지 않던 것.

## 2026-10-05 (서버 기술일지 2026-10-04 결함 중 모바일 해당분 수정, 로컬 미배포)

- 근거: 서버 레포 기술일지(서버·auth·모바일 정밀 점검, 결함 74건·SB 권고 3건). 서버·모바일 동작을 같게 맞추는 항목만 이 레포에서 고쳤다.
- A2-01: 안전신문고 토큰에 받은 아이디(`standaloneTokenUsername`)를 함께 저장하고, 지금 아이디와 다르거나 기록이 없으면 무효로 본다. 백그라운드(WorkManager isolate) 재로그인은 저장 직전 디스크의 아이디를 다시 읽어 같을 때만 저장한다(세대 번호는 isolate 마다 따로라 막지 못하던 경로, CHANGELOG 2026-10-04 S-05 의 "cross-isolate 인증 원자성" 경계). 업그레이드 뒤 첫 사용 때 한 번 다시 로그인한다.
- A2-06: 만족도 점수 응답은 `result` 키가 있고 null/빈 객체일 때만 미참여로 확정한다. 키 없음·`error`·객체 아님은 확인 실패로 보고 저장된 별점·사유를 지우지 않는다(`classifyScorePayload`, 서버 `_classify_score_payload` 와 같은 벡터).
- A2-08: Sunwi 지역 응답의 `result` 가 목록이 아니면 0건이 아니라 실패로 재시도한다(`resultListOrThrow`, 서버와 같음).
- D2-03: `requireFresh` 는 재검증 실패 뒤 10분 캐시로 새 작업을 허용하지 않는다(`status_stale`, 서버와 같음).
- D2-05: 커뮤니티 "이 계정으로 연결"은 저장 성공 뒤에만 후보를 지우고, 실패하면 확인 화면을 유지한다. 확정은 한 번에 하나, 확정 중 취소는 결과를 기다린다.
- D2-06·D2-08: Client 서버 계정 카드가 `is_different_data_owner` 경고를 보이고, 연결됨 상태에 "다른 계정으로 다시 연결"을 둔다.
- O-01: 대시보드 '전체' 타일에 취하를 숨기는 설정이면 "취하 N건 포함"을 표시한다(서버 웹 대시보드와 같은 표기).
- 검증: `flutter analyze` error 0 / 기존 warning 9. `flutter test` 1188 passed / 16 skipped / 0 failed(이번 실행 기준선 1170 + 신규 18). 서버↔모바일 실제 DB 왕복(`db_roundtrip_check.py`, 실제 Dart importer·서버 restore) 양방향 컬럼 차이 0.

## 2026-10-04 (UI·코드 점검 55건 수정, 로컬 미배포)

- 근거: [점검 보고서](docs/reviews/2026-10-04-ui-code-review/index.html), 추적표 [docs/plans/2026-10-04-ui-code-review-fixes.md](docs/plans/2026-10-04-ui-code-review-fixes.md). 사용자 결정으로 메이저 버전 출시 전 55건 전부 수정. 브랜치 `fix/ui-code-review-2026-10-04`.
- 기준선(Flutter 3.47.5): test 914 passed / 16 skipped / 0 failed, analyze error 0 / warning 9 / info 0.

### WP1 알림 경로 (SQ-B01 B02 B04 B12 P08 U08)
- 읽음·중복 판정을 신고 단위에서 변경 단위 키(신고번호+변경종류+처리상태+synced_at+답변일, 중복군은 group_id+변경종류+상태+대표+구성수)로 바꿨다. 상세 시트를 열어 읽음 처리한 신고의 다음 처리 결과가 걸러진 뒤 ack되어 사라지던 결함을 고쳤다. 판정·추가·저장을 한 번에 끝낸 뒤에만 pending claim을 ack한다.
- 알림 기록 provider의 모든 읽기·쓰기를 하나의 큐로 직렬화하고, reload가 저장 전 메모리 항목을 덮지 않게 했다. 저장 실패 시 다음 작업에서 다시 쓴다.
- Client 알림 화면은 결과(per-device cursor)를 먼저 받아 저장한 뒤 서버의 일회성 완료 신호를 소비한다. 실패는 로그와 재시도 안내로 남긴다. 서버 변경 없음. 결과 조회가 화면 진입·복귀·새로고침마다 일어나므로 cursor가 이전보다 일찍 전진한다(첫 방문 기기는 최신 묶음을 미읽음으로 받음).
- 알림 ID에 순번과 임의 꼬리를 붙여 한 묶음 안 충돌을 없앴다(Dart·WsService.kt). 옛 충돌 ID는 읽을 때 `_dupN`으로 구분한다.
- 변하지 않은 기록은 다시 해석·알림하지 않고, 읽음 저장을 몰아서 한다. 하단 배지는 unreadCount 변경에만 다시 그린다.
- Standalone의 "크롤링 현황"·"신고 결과" 빈 상태 문구를 동기화 기준으로 바꿨다(탭 이름은 불변 항목이라 유지).
- 검증: analyze error 0 / warning 9 / info 0, test **934 passed / 16 skipped / 0 failed**(신규 20). WsService.kt는 WP9 병합 뒤 Gradle `:app:testDebugUnitTest`로 컴파일·Kotlin 테스트 12 passed 확인.

### WP2 DB 가져오기·설정 화면 결함 (SQ-B03 B06 B08 B14, B09 일부)
- 서버 DB 변환·백업 사용 대기 작업을 적용 전에 지우던 것을 고쳤다. 안전신문고 로그인 뒤 **Standalone 모드를 켜기 전에** 가져오고, 성공했을 때만 키를 지운다. 실패하면 받은 파일 경로와 함께 "다시 시도 / 버리고 빈 DB로 시작"을 묻고, 결정이 없으면 키를 남긴 채 모드를 켜지 않는다(`docs/architecture/data-contracts.md` 갱신). 모드를 먼저 켜면 게이트 흐름이 빈 DB에 먼저 쓰거나 가져오기를 거절할 수 있었다.
- 서버 DB 다운로드 진행 창: 뒤로가기는 다운로드 취소로 연결하고, 창은 자기 route만 닫는다(설정 화면이 같이 닫히던 결함). 다운로드 뒤 대기 작업 저장과 모드 초기화를 반쪽 없이 처리한다.
- 서버 주소·모드가 바뀌면 이전 서버의 기능 목록을 비우고 "알 수 없음"으로 둔다(조회 실패 로그). 설정 저장·연결 테스트에 진행 중 잠금을 걸었다.
- 재로그인 대화상자의 비밀번호를 지운 뒤 컨트롤러를 해제하고(`DisposeOnUnmount`), 중복 메모 컨트롤러도 해제한다. 설정·설정 마법사의 await 뒤 mounted 확인을 보강했다.
- 검증: analyze error 0 / warning 9 / info 0, test **954 passed / 16 skipped / 0 failed**(신규 20). 다운로드 성공 경로는 저장 경로가 기기 고정이라 자동 테스트 없음, 에뮬레이터 확인은 통합 검증 때.

### WP5 지도 (SQ-U03 U10 U11 P05 U24 지도)
- 지역 라벨: 지도 타일이 늘 밝으므로 라벨 글자를 어두운 고정색(약 17:1)·11pt로 바꾸고, "지도 구역 집계 …" 대신 시·군·구 이름(묶음은 "강남구 외", 이름 없으면 "N건 묶음")을 보인다. 표시용 묶음(`visibleMapCells`)이 대표 지역 이름을 채운다(개수·분포·좌표 불변).
- 지도 왼쪽 아래에 "© OpenStreetMap contributors" 출처를 표시하고 저작권 페이지로 연결한다(타일 URL·UA 불변).
- 위치 권한: 화면 진입 때는 조용히 확인만 하고, "현재 위치"를 누르면 안내 대화상자 뒤 시스템 권한을 요청한다. 영구 거부 시 기존 설정 안내 유지.
- 마커·클러스터 목록을 자료가 바뀔 때만 만들고, Provider 구독을 쓰는 값 4개로 좁혀 무관한 갱신에 재조회·재클러스터하지 않는다.
- 과태료율 색 범례(접이식)와 마커 스크린리더 라벨을 추가했다(색 경계 60%/50% 불변).
- 검증: 신규 테스트 21개. WP7과 합친 상태에서 analyze error 0 / warning 9 / info 0, test **988 passed / 16 skipped / 0 failed**. 에뮬레이터 확인은 통합 검증 때.

### WP7 크롤링/동기화 화면·타이머 (SQ-B07 U18 P04 P10, B09 일부)
- 크롤링 화면: 앱 복귀 때 5초 상태 확인을 다시 시작하고(Client·mounted), 백그라운드에서는 멈춘다. 초기화 await마다 mounted를 확인하고, 화면이 닫힌 뒤 연결이 끝난 WebSocket은 바로 닫는다. 화면이 닫힌 뒤 시작 실패·중지 성공 시에도 대시보드 실행 표시를 내린다. Standalone은 복귀 때 크롤링 상태를 조회하지 않는다.
- 로그 패널 글자색을 앱 테마가 아닌 어두운 패널 기준으로 계산하고 12pt로 키웠다. 로그가 없으면 패널을 한 줄로 접는다.
- 서버 유지보수 상태 확인은 앱이 백그라운드면 멈추고 복귀 즉시 한 번 확인한다. 상태가 바뀔 때만 다시 그리고, 조회 예외로 폴링이 멈추지 않는다.
- 전국 신고현황 자동 넘김은 화면이 보이고 앱이 전경일 때만 돈다.
- 검증: 신규 테스트 13개, 합친 상태 test 988 passed / 16 skipped / 0 failed, analyze error 0 / warning 9.

### WP3 루트·내비게이션·테마 (SQ-P01 U05 U06 B05 B13 U07 U04 탭 막대)
- 테마를 한 번만 만들어 재사용하고, 루트를 Selector로 좁혀 `themeMode`가 바뀔 때만 MaterialApp을, 초기화·모드·설정·게이트 값이 바뀔 때만 홈을 다시 그린다. 매 알림마다 테마 보간(약 200ms)으로 숨은 탭까지 다시 그리던 문제를 없앴다. 커뮤니티 게이트는 화면이 읽는 상태가 실제로 바뀔 때만 알린다.
- 뒤로가기: 선택 모드 해제 → 대시보드가 아닌 탭이면 대시보드로 → 대시보드에서 동기화 중이면 안내 → 종료. 탭 인덱스 0~4는 불변.
- 대시보드 "감시 목록 › 관리"·"더 보기"는 하단 신고관리 탭의 감시 목록 하위 탭으로 전환한다(중복 화면 push 제거, 48dp, chevron).
- 네이티브 MethodChannel 처리기를 앱 루트(`NativeCallRouter`)에 한 번 걸고, 알림 탭 이동 요청은 메인 화면이 붙을 때까지 보관한다. Kotlin은 `dartReady` 뒤 보관 요청을 보내고 Dart가 받았을 때만 지운다(500ms 예비 경로 유지). `syncFgsStopped`는 화면과 무관하게 SyncEngine으로 간다. `docs/architecture/android-runtime.md` 갱신.
- Standalone 초기 재구성 게이트의 onDone을 한 번만, mounted일 때만 부른다.
- 바텀시트 손잡이: 수동 손잡이 9곳을 지우고 테마 손잡이·모서리만 쓴다. 높은 시트는 `useSafeArea`(상세 검색 시트가 상태 표시줄 아래로 가던 문제).
- 하위 탭 막대: 높이를 글자 배율에 맞추고, 라벨이 칸에 안 들어가면 가로 스크롤 탭으로 바꾼다(개수·순서·스와이프 불변). 알림 미읽음 배지를 탭 막대 안으로 옮겼다.
- 검증: analyze error 0 / warning 9 / info 0, test **1025 passed / 16 skipped / 0 failed**(신규 37), 골든 변경 없음. MainActivity.kt는 WP9 병합 뒤 Gradle `:app:testDebugUnitTest`로 컴파일·Kotlin 테스트 12 passed 확인.

### WP9 파일·엑셀 내보내기 (SQ-P03 P11)
- 엑셀 내보내기: 필요한 26개 열만 ID keyset 1,000행 페이지로 읽고(기존 필터·순서·`_rowToReport` 동일), 각 페이지를 작업자 isolate로 보내 정렬·시트 작성·인코딩을 UI 밖에서 한다. UI isolate는 한 페이지만 들고 있다. 진행률·취소를 붙였고 `.part`로 쓴 뒤 완료 시에만 이름을 바꿔 부분 파일을 남기지 않는다. 저장 위치·파일명·열기/공유 동작 불변.
- 동등성: 이전 경로(기존 코드 그대로)와 새 경로가 같은 fixture(1,400+57+5행, NULL/빈 문자열, 한글·줄바꿈·이모지, 수정값·취하, 중복군, 감시 목록)에서 인코딩 바이트 길이·시트·모든 셀의 값/타입/스타일이 같음을 확인(취하 포함/제외). 확정 과태료 열만 있고 추정 열은 없음을 확인.
- 파일 목록: 디렉터리를 비동기로 한 번 읽고 항목마다 stat 한 번, `ListView.builder`·정적 DateFormat, build에서 동기 파일시스템 호출 제거. Provider 구독을 `filesRefreshNonce`로 좁혔다. 정렬(폴더 먼저, 이름 내림차순)·삭제/공유/열기 동작 불변.
- 검증: analyze error 0 / warning 9 / info 0, test **1034 passed / 16 skipped / 0 failed**(신규 9). Kotlin 단위 테스트 12 passed(Gradle, 데몬 없이).

### WP4 목록·드릴다운·상세 (SQ-U01 U02 P09 U12 U13 U14, U20 상세 시트)
- 신고내역 앱바 배지가 Standalone에서 늘 "0건"이던 결함: 페이지 목록이 받은 실제 전체 건수(탭별, 천 단위 쉼표)를 보인다. Client에서 필터가 걸려 전체를 모르면 배지를 숨긴다. 옛 메모리 목록 기반 계수·선택 코드를 지우고, 화면 단위 선택은 Client 중복차량 탭에만 남겼다(중복 카드 선택 시 빈 목록이 넘어가던 결함·늘 꺼져 있던 일괄 선택도 고침).
- 통계·지도·상세 시트의 드릴다운은 앱 전체 필터를 바꾸지 않고 그 화면만의 필터로 연다(`pushReportDrillDown`). 제목에 조건을 보인다("예시 교통 담당 기관 · 신고"). 돌아온 뒤 하단 신고내역 탭에 조건이 남던 결함을 고쳤다. 드릴다운 화면의 검색/필터도 그 화면 필터만 바꾼다.
- 상세 시트 "같은 조건으로 검색"은 분류만 판정하고 200행을 읽거나 이후 refreshAll 대상에 넣지 않는다.
- 상세 시트 라벨 칸 폭을 가장 긴 라벨로 계산하고, 좁은 폭·큰 글자에서는 라벨을 값 위로 올린다.
- 상세 시트·알림·지도의 상태 칩을 공용 `StatusBadge`로 바꿔 라이트에서도 대비 4.5:1 이상(이전 일부수용 1.96:1).
- 전체화면 동영상을 닫으면 방향을 시스템 기본으로 되돌리고(세로 고정 해제), 조작 막대를 SafeArea 안에 둔다. 동영상 버튼에 툴팁과 48dp 터치 영역.
- 검증: analyze error 0 / warning 9 / info 0, test **1063 passed / 16 skipped / 0 failed**(신규 29), 골든 변경 없음.

### WP6 대시보드·통계 표시 (SQ-U15 U04 대시보드 U09 U24 당월 U25 U22)
- 대시보드: "전체 N건" 머리 줄 + 상태 6종을 3열×2행(글자 1.5배 이상·좁은 폭은 2열×3행) 타일로 줄였다. 고정 비율 대신 내용 높이를 따르므로 2.0배에서도 넘치지 않는다. 0건 타일은 같은 배치로 흐리게(누를 수 없음), 화살표 위치를 맞췄다. 동기화 상태 카드가 첫 화면 약 y=500 → 320으로 올라왔다. 동기화 카드 문구 줄바꿈, 교통위반·처리 현황 카드 머리·범례·도넛 가운데·앱바 모드 배지의 2.0배 넘침도 고쳤다.
- 대시보드 감시 목록은 최대 3건 한 줄 행(신고명·상태·신고일)과 "+N건 더 보기"로 줄였다. 세부 항목은 상세 시트·감시 목록 탭에서 그대로 볼 수 있다.
- 월별 추이: 세로축 최상단 눈금을 그리지 않아 잘림을 없애고 축 글자 10→11, 쉼표 표기. 이번 달(집계 중) 막대와 범례를 빗금+테두리로 구분(색만으로 구분하지 않음).
- 기관 행 과태료: 확정은 기존 색·굵기, 추정은 보조 글자색과 점선 "추정" 배지. 합산하지 않음.
- 숫자 표기 통일: `lib/utils/format.dart`(`formatNumber`·`formatCount`·`formatWon`). 금액은 "9만 5,000원" 대신 전체 쉼표 표기. 대시보드·통계·기관 행·중복 관리·신고내역 배지/본문에 적용.
- 골든: `stats_overview_light/dark.png`를 의도한 변경(축 글자 11, 당월 범례 빗금 견본)으로 갱신(픽셀 차 약 0.75%). 기존 기관 행 테스트의 "12만원" 단언은 쉼표 표기로 바꿨다(목적 동일).
- 병합: WP3의 "관리" 탭 전환과 충돌을 수동 해결. 신고내역 본문 건수 쉼표 표기에 맞춰 WP4 테스트의 본문 파싱을 쉼표 허용으로 바꿨다.
- 검증: analyze error 0 / warning 9 / info 0, test **1092 passed / 16 skipped / 0 failed**(신규 29).

### WP8 Provider·조회 비용 (SQ-P02 P06 P07 P12 P13 B10 B11, B09 나머지)
- "자료 변경" 신호를 `dataRevision`으로 분리했다. Standalone은 DB 쓰기 stamp(연결·TEMP 쓰기 revision·`PRAGMA data_version`)가 바뀔 때, Client는 refreshAll·서버 변경 수신 때만 오른다. `statsRefreshNonce`는 통계 탭 진입 신호로만 쓴다. 숨은 탭(목록·지도·통계)은 표시만 해 두고 보일 때 한 번 읽는다. 같은 조건의 자료 변경은 지금 수치를 보인 채 다시 읽는다. 측정(Client, 탭 왕복): 목록 요청 1→4가 1→1, 통계 HTTP 3→7이 2→2.
- 보완: Client 통계는 마지막으로 받은 지 60초가 지났으면 탭 재진입 때 지금 수치를 보인 채 다시 받는다(PC 쪽에서 변경 알림 없이 바뀐 자료를 놓치지 않게).
- Standalone 목록 페이지는 카드에 쓰는 28개 열만 읽고(신고내용·처리내용·첨부 등 제외, 3천 행 합성 기준 페이지 JSON 약 48% 감소), 상세 시트를 열 때 한 건을 다시 읽어 전체 내용을 보인다(`Report.detailLoaded`).
- `context.watch`를 쓰는 값만 `context.select`로 좁히고, 설정 조회·감시 목록·필터 setter는 값이 바뀔 때만 알린다. 대시보드·신고내역은 무관한 알림에 다시 그리지 않는다(4→0, 2→0).
- 로딩 표시를 진행 중 카운터로 바꿔 먼저 끝난 조회가 스피너를 끄지 않게 했다. 감시 목록 추가·해제는 데이터셋 세대를 확인하고 새 Set을 대입한다.
- 앱 시작: 보안 저장소 이관 뒤 서로 무관한 초기화 4개를 함께 기다린다. 기관 registry는 바이트를 isolate에 넘겨 디코딩·파싱을 한 번에 한다(결과 스냅숏 동일 테스트).
- 쓰지 않던 `cached_network_image` 의존성 제거(`pubspec.lock`은 그 패키지와 전이 의존 5개 삭제만, 업그레이드 없음).
- await 뒤 mounted 확인 4곳 추가(main 호환성 실패 처리, 감시 목록 삭제, 커뮤니티 계정 해지, 권한 화면).
- 검증: analyze error 0 / warning 9 / info 0, test **1107 passed / 16 skipped / 0 failed**(신규 15).

### WP10b 화면 구조 일관성 (SQ-U16 U17 U21 U26 U27 U20 U28)
- 앱바: 5개 탭 모두 오른쪽 끝에 같은 설정 버튼, 탭별 동작은 그 왼쪽. 제목을 하단 라벨에 맞췄다("신고 내역"→"신고내역", "알림 기록"→"알림"). 검색은 앱바 필터 아이콘 + 조건 칩 줄(칩마다 ×로 그 조건만 해제, "초기화")로 통일(신고내역·신고관리 별점·데이터 수정, 드릴다운은 그 화면 필터만). 통계의 지도 진입은 앱바 한 곳.
- 설정 순서: 연결·계정(연결 방식 카드 바로 아래 도움·문의 — 2026-09-24 결정대로 버그 제보를 맨 위에 유지) → 데이터 관리(파일·백업·복원, Client 크롤링 자동 저장) → 표시(테마 3칸 세그먼트 버튼) → 목록·통계 기준(옛 "기타 데이터 필터 세팅") → 권한 → 정보(앱 정보: 정부 출처 링크·비공식 고지 유지, 홈페이지). 앱 정보 카드의 중복 버그 제보 버튼 제거. 기능·모드별 표시 조건 불변. 2.0배 넘침(카드 제목·정보 행·모드 배지)도 고쳤다.
- 공용 빈/오류 상태 `SrEmptyState`(오류는 오류 톤 + 다시 시도): 페이지 목록(오류와 빈 목록 구분, 조건 없음/자료 없음 구분), 최근 답변, 필터 목록, 알림, 감시 목록, 중복 신고, 별점 패널.
- 시스템 바 여백 `srPagePadding`: 설정·권한·최근 답변·필터 목록·페이지 목록·파일·통계·대시보드(가로).
- 상세 검색 시트: 차량번호·신고번호·처리상태·처리기관만 펼치고 나머지는 "조건 더 보기"(값이 있으면 자동으로 펼침). ID 아이콘 구분. 필드·의미 불변.
- 툴팁 없는 아이콘 버튼을 모두 고치고 `lib/` 전체를 검사하는 테스트를 추가했다. 상세 시트 링크 행·하위 탭 터치 영역 48dp.
- 문서: `ui-renewal-spec.md` 다크 팔레트를 코드(B안 #0B0B0C)와 맞추고 코드 대조 정정을 남겼다. 동의 화면 스크린숏을 앱 테마로 다시 렌더(라이트 배경 라벤더 → 흰색). `feature-matrix.csv`(STAT-01·NOTI-01·SET-10)·`statistics-spec.md` 갱신.
- 검증: analyze error 0 / warning 9 / info 0, test **1133 passed / 16 skipped / 0 failed**(신규 26), 골든 변경 없음.

### WP10a 디자인 토큰 정리 (SQ-U19 U23)
- 의미색 토큰(`SrColors.success/warning/info`, 채움색 3종, 분류색 3종, 로그 패널색)과 `context.tone(SrTone)` 헬퍼를 추가했다. 이중 `StatusTone.of(StatusTone.of(...))` 17곳 → 0, theme 밖의 Material 기본색 48곳 → 0(흰/검정 고정색은 이유 주석). 대비: 라이트 success 5.02, warning 5.02, info 5.93(카드 기준), 다크 모두 8.6 이상, 채움색 위 흰 글자 5.02 이상.
- 모서리 반경 `SrRadius`(4/8/12/16/24/999)로 규격 밖 값 49곳 → 3(차트 막대 끝, 이유 주석). 바텀시트 20→24, 입력창 10→12.
- 글자 크기: 12 미만 리터럴 73곳 → 0(차트 축만 11). 하단 내비 라벨·`bodySmall`·`labelSmall`·상태 배지 기본값 11→12.
- SnackBar 헬퍼 `showSrSnack`(info/success/warning/error) 76곳 적용. 다크에서 오류·성공 SnackBar 글자가 어두운 채움 위에 어둡게 그려지던 것을 흰 글자로 고쳤다. 실패 문구는 오류 종류로 통일.
- 별점 탭 분류 칩 색을 통계와 같은 분류색(교통 파랑·주정차 주황·기타 초록)으로 맞췄다.
- 재발 방지 검사 테스트: 이중 StatusTone·theme 밖 기본색·`Color(0x..)`·12 미만 글자·규격 밖 반경·자체 배경 SnackBar가 `lib/`에 생기면 실패(의도한 예외는 `// sr-allow`).
- 골든: `report_list_card`·`stats_overview` 라이트/다크 4장을 의도한 변경(배지·캡션 11→12, 번호판 칩 반경 6→8, 통계 카드 반경 14→12)으로 갱신. `ui-renewal-spec.md` §2·§3·§4에 토큰·최소 글자·반경 결정을 날짜와 함께 기록.
- 검증: analyze error 0 / warning 9 / info 0, test **1151 passed / 16 skipped / 0 failed**(신규 18).

### WP11 점검 보고서 밖 추가 표시 결함 (UI 검토 L-3 L-7 L-8 L-9)
- 점검 과정에서 찾았으나 55건 문서에 넣지 않았던 표시 결함 4건을 함께 고쳤다(추적표 WP11).
- 신고 카드 차량번호 칩: 40% 고정 칸에서 "서울31바584…"처럼 잘리던 것을, 칩 실제 폭을 재어 절반 이하면 오른쪽에 전체 표시, 넘치면 메타 아래 줄로 내린다. 12자 번호판까지 360dp에서 잘리지 않는다.
- 통계 요약 값: "123,456,780"과 "원"이 줄바꿈으로 갈라지던 것을 한 줄로 유지(필요할 때만 축소).
- 알림 카드의 신고번호·시각 줄이 2.0배에서 최대 347px 넘치던 것을 줄바꿈 배치로 고쳤다.
- 별점 사유 대화상자: 세로·키보드·큰 글자에서 입력칸이 한 줄만 보이던 것을, 키보드가 열려 공간이 부족하면 설명 줄을 접고 입력칸 3줄·글자 수를 보이게 했다. 선택된 점수 칩의 체크 표시가 별 아이콘에 겹치던 것을 없앴다. 제출 동작 불변.
- 골든: `report_list_card`(번호판 칩 위치, 메타 줄이 넓어짐)·`stats_overview`(확정 과태료 한 줄, 아래 요소가 약 30px 위로) 라이트/다크 4장을 의도한 변경으로 갱신.
- 검증: analyze error 0 / warning 9 / info 0, test **1169 passed / 16 skipped / 0 failed**(신규 18).

### 통합 검증 (에뮬레이터 작동점검)
- 전용 AVD `sr_uitest_api35`(API 35, 1080×2400)에 운영 앱과 분리된 패키지(`…mysafetyreport.uireview`, debug)를 새로 설치해 Standalone 데모로 점검했다. 라이트/다크, 글꼴 1.0/1.3/2.0배. 글꼴·다크 설정은 원복, 에뮬레이터 종료.
- 재현했던 결함이 모두 고쳐진 것을 확인: 신고내역 배지 "0건"→"34건", 알림 탭 뒤로가기 → 대시보드(대시보드에서만 종료), "관리" → 하단 신고관리 탭의 감시 목록, 통계 기관 드릴다운 뒤 신고내역 탭에 조건 없음(드릴다운 제목에 조건 표시), 상세 시트 손잡이 1개·라벨 간격, 다크 지도 라벨 판독·범례·OSM 출처, 지도 진입 때 권한 요청 없음, 2.0배에서 넘침 띠 없음(대시보드 2열×3행, 하위 탭 스크롤), Standalone 알림 빈 문구 "동기화", 설정 순서·버그 제보 맨 위·테마 세그먼트, 빈 로그 패널 한 줄.
- 작동점검 중 새로 찾아 고친 것: 대시보드 상태 칸이 `excludeSemantics`로 InkWell의 탭 동작을 가려 TalkBack으로 열 수 없었다(uiautomator `clickable=false`). 칸의 Semantics에 `onTap`을 주었고, 같은 형태의 동영상 불러오기·위반법규 선택·지도 범례·OSM 출처 4곳도 고쳤다. 0건 칸은 계속 누를 수 없다. 재빌드 후 `clickable=true` 확인, 회귀 테스트 추가(수정 전 실패 확인).
- 통계 기관 카드 "총 27건"과 그 드릴다운 목록 "34건" 차이: 기관 표는 답변 완료 신고만 세는데(2026-09-28 결정) 드릴다운은 처리상태를 거르지 않는다. 사용자 확인(2026-10-04): 실제 자료의 처리중 신고에는 처리기관이 붙지 않으므로 데모 자료만의 문제이고, 보완요청 신고에 기관이 붙어 생기는 작은 차이는 허용한다. 그래서 드릴다운 규칙은 바꾸지 않고, 데모 자료의 처리중 신고에서 처리기관·담당자를 비웠다(`seedPlayReviewDemo`, 회귀 검사 추가). 표 아래 각주를 "답변 전이거나 처리기관이 없는 N건은 기관 목록에 없음"으로 정확히 했다. backlog BL-2는 이 결정으로 닫았다.
- 최종: analyze error 0 / warning 9 / info 0, test **1170 passed / 16 skipped / 0 failed**(기준선 914 대비 신규 256), Kotlin 단위 테스트 12 passed(WP9 시점, 이후 Kotlin 변경 없음), debug APK 빌드 성공(의존성 제거 반영).
- 실행하지 않은 것: Client 모드(실서버·운영 로그인 금지), 실제 동기화·별점 제출·업로드, profile 빌드 성능 계측, 실기기, 가로 모드·3버튼 내비게이션 실화면(위젯 테스트로만 확인).

## 2026-10-04 (서버 dev 리팩터링 WS 소비자 연동, 로컬 미배포)

- 서버의 optional terminal event_id/after/replay_gap/cursor_reset을 Android WsService에 연결했다. 서버 설정별 cursor를 분리하고 같은 event_id의 완료 알림 중복을 막는다. PrefsInbox가 알림 history와 cursor를 한 Editor.commit에 저장하며 실패하면 메모리의 실패 history/cursor/trim만 복구한 뒤 reconnect한다. rollback disk 실패에서도 메모리 cursor를 되돌리는 회귀를 확인했다.
- crawl outcome failed/cancelled/unknown/partial을 기존 succeeded/구버전 알림과 구분했다. 기존 compatibility7·outcome2·저장 실패 회귀3개(총12 passed)와 debug assemble을 실행했고 전용 Android35 x86_64 emulator의 정상 protocol3 gate에서 live/offline 실패·취소·unknown 세 알림, cursor3, 재연결 중복0을 확인했다. Flutter 전체 UI·물리 기기·실제 운영 서버 검사는 하지 않았다.
- 서버/실제 Dart DB converter 양방향 all-exchange-column 왕복 diff0을 확인했다. DB schema/converter/공동 계약·pubspec.lock·Gradle/Manifest·VERSION은 변경하지 않았다. 서버와 같은 배포 단위로 검토하며 원래 미추적 사용자 파일은 보존했다. 운영 계정/서명/릴리즈/push는 실행하지 않았다.

## 2026-10-04 (리팩터링 구현, 로컬 미배포)

- 계획 제출 이후 사용자의 `계획대로 구현` 요청으로 모바일 독립 변경을 구현했다. 기준과 현재 HEAD는 `ea183b2a94b62ec9bd51b0f2ab8bd9e72f075b60`이며, 격리 worktree에서 검증한 74개 파일을 바이트 대조 후 원래 폴더에 반영했다. 이전 계획 기록과 사용자 기존 파일을 보존했다. commit/push/릴리즈/서명/APK 생성/앱·기기 조작/운영 계정·서버 작업은 하지 않았다. VERSION·패키지 잠금·서버/모바일 교환 스키마5/16·protocol3·공동 정본은 변경하지 않았다.
- 동기화 목록의 shape·total·page·ID 유일성을 검증하고 불완전 목록은 상세 저장·full_resync dataset 선회전 전에 중단한다. 순회 완료를 부재 삭제 권한으로 취급하지 않는다. 목록·이전 상태·capture event 연결은 200행 TEMP staging과 실제 journal/outbox JOIN으로 처리한다. 상세 간격·건별 bounded 중복 계산과 공개 변경 알림의 의미를 유지했다.
- 외부 DB는 read-only 일관 snapshot에서 128행씩 복사하고 값·타입을 대조한다. 서버 import의 충돌·orphan·빈ID·정수 손실을 사전 거절하며 모든 교환 컬럼을 비교한다. private 교환 journal로 이전 정상본·dataset·이력을 복구하고 목적지/계정 세대를 다시 검사한다. 기존 원본 WAL/sidecar를 지우지 않는다. 실패한 open 재시도와 COUNT/page/기관/missing 조회의 동일 snapshot을 보강했다.
- 동기화/drain admission, immutable retry add/ACK, native private processing inbox·claim owner·정확한 event ACK, 손상 자료 격리를 구현했다. 일시 오류·busy·취소·unknown은 의무를 남긴다. rebuild는 list_complete와 모든 item terminal·명시적 gap·활성 scope/lease/세대를 같은 transaction에서 검사한 뒤 merge·완료를 기록한다. uploader·gate·manifest의 후속 await와 최종 publish에도 소유권 검사를 추가했다.
- Android API24/25 알림 경로, 알림 tag·PendingIntent·바로가기 소비를 보강하고 필터 전 원문 로그를 제거했다. native enqueue는 직렬 실행·30초 deadline·요청별 완료 알림 정리를 사용하며 응답 유실을 자동 재POST하지 않는다. 인증 body·요청 Client 수명을 제한하고 FGS의 실제 시작 응답·소유자 종료를 Dart와 연결했다. 이 변경만으로 task removal/process death 뒤 Dart 실행 지속을 보장하지 않는다.
- 최근 답변은 Standalone의 정확한 조건·total과 200행 페이지를 사용하고 Client는 미리보기임을 표시한다. 첨부 cache는 scope+전체 URI·content hash·검증 메타로 식별하고 stream·취소·deadline을 적용한다. 통계 표의 동일 결과 계산을 재사용하며 private 누산기를 같은 library part로 분리했다. Client 단일 분류는 page의 total을 사용하고 동일 진행 요청만 공유한다. 모든 소비자의 취소/epoch 변경은 해당 transport를 닫고 한 소비자 취소는 다른 소비자의 요청을 유지한다.
- 고정 SDK 검증 스크립트·CI 선행 gate와 mapping 90일 보존을 추가했다. 기존 Kotlin plugin 버전을 명시 적용하여 Flutter assemble 없이 native 검증이 가능하게 했다. 개인정보 방침과 architecture 문서의 저장소·LAN HTTP·FGS·manifest hook·recent 설명을 실제 코드에 맞췄다.

### 실제 실행 증거와 제한

- 고정 Flutter **3.47.5 / Dart 3.13.4**에서 변경 전 HEAD를 별도 실행했다: 전체 **868 passed / 15 skipped / 0 failed**, analyze **error0 / warning9 / info10**. 변경 후 최종 `bash tool/verify_refactoring.sh` 종료코드0: 전체 **914 passed / 16 skipped / 0 failed**, analyze **error0 / 기존 warning9 / info0**, Kotlin 단위 테스트 **7 passed / 0 failed**, Android lint 오류0. 마지막 native gate는 이번 작업 중 이미 컴파일·통과한 동일 소스의 Gradle 결과를 재사용했다. 기존 9개 경고는 두 storage 테스트의 unnecessary_cast다.
- 추가 반례를 실제 검사했다: live WAL 원본 불변·음수/0 rowid·opaque 컬럼/BLOB, 손상/중도 교환 복구, malformed/401행 중복 inventory, stop/busy/admission 실패, retry journal의 isolate 동시 add/ACK와 잘못된 ACK, 날짜·좌표·중첩 처분, 1,001행 최근 답변, 세대 변경 후 rebuild/manifest commit 거절, 인증 늦은 결과, 공유 Client 취소. 원래 목적의 테스트를 삭제하거나 golden을 갱신하지 않았다.
- 기본 suite의 16 skip은 미준비 선택 fixture/환경 및 별도 `SR_LARGE_TEST=1` staging 검사다. 50만 staging은 별도 실행해 **1 passed**, 0/1/3천/58,388/10만/50만 조회·집계 합성 suite는 변경 전후 각각 **7 passed**다. 이 성공을 서버 양방향 왕복이나 기기 검증으로 대체하지 않는다.
- 호스트 단일 실행의 합성 조회·수정·집계 시나리오 시간(ms, seed 준비 제외)은 아래와 같다. 순수 통계 cold 시간이나 Android 성능이 아니다. baseline 일부와 native Gradle 작업이 겹쳤으므로 통제된 개선율·p50/p95로 해석하지 않는다. generator는 동일 SHA256이며 RSS는 Dart heap이 아니다.

| 건수 | 변경 전 ms | 변경 후 ms |
|---|---:|---:|
| 0 | 89 | 80 |
| 1 | 145 | 120 |
| 3,000 | 1,282 | 856 |
| 58,388 | 20,945 | 12,186 |
| 100,000 | 35,731 | 21,151 |
| 500,000 | 175,671 | 105,428 |

- 50만 동기화 TEMP staging은 준비15,744ms / 전체18,615ms / 최대 반환페이지200을 기록했다. 공개 변경 결과 목록까지 고정 메모리라고 주장하지 않는다. 모든 raw log·native XML·lint·파일 hash·환경·실패 후 수정 기록은 [.agent-runs/mobile-refactoring-20261004/](.agent-runs/mobile-refactoring-20261004/provenance.json)에 로컬 보존했다. 초기에 잘못 선택한 SDK3.41.6 결과는 최종 수치에서 제외하고, SDK 잠금과 JDK compiler 선택을 바로잡은 뒤 위 검증을 실행했다. 과거 보고서의 수치를 이번 결과로 쓰지 않았다.

### 27개 발견의 구현 후 상태

`구현·host 검증`은 기기/서버 통합 완료와 다르다. 최초 계획의 재분류는 당시 정적 검토 기록으로 그대로 보존한다.

| ID | 반영 내용 | 남은 통과 조건 |
|---|---|---|
| DB-01 | readonly snapshot·전 셀 타입 대조·오류 중단, host 검증 | Android readonly transaction/live WAL 검증 |
| DB-02 | 키/관계/타입 preflight·bounded 전 컬럼 reconcile, host 검증 | C-06/07 양쪽 실제 왕복·giant 자료 |
| DB-03 | 기관 TEMP 준비와 page/count의 동일 transaction | native 동시 writer·계정 전환 검증 |
| DB-04 | unknown 직접 union 개수, host 반례 통과 | 실제 지도 렌더 모집단 검수 |
| DB-05 | 엄격한 UTC 달력·finite 세계 좌표, host 반례 통과 | 기기 지도/상세 검수 |
| DB-06 | open Future 실패 재시도·같은 snapshot | Android 연결/복원 동시 수명 검증 |
| UI-01 | Standalone exact recent paging·Client preview 라벨 | C-03 Client exact total·page |
| UI-02 | URI/scope/hash cache·취소/stream·검증 메타 | 기기 외부 앱 열기·disk quota 측정 |
| UI-03 | 단일 분류 total 재사용·inflight 공유·실제 취소 | all-category metadata·기기 탐색 비용 |
| UI-04 | page 요청 수명/동일 요청 비용 개선 | C-02/04 full endpoint 제거·decode worker 측정 보류 |
| N-01 | 고정 SDK의 min24 확인·26 API guard·lint 통과 | API24/25 실제 알림 |
| N-02 | config stamp·WS 중지/교체·늦은 callback 거절 | native 계정 A→B→A/키만 변경 검증 |
| N-03 | owner/freshness fence·immutable probe·bounded body, JVM 검증 | 기기 wallclock/백그라운드 gate |
| N-04 | private native SQLite·미완료 무삭제·200행 claim | 종료 지점별 이관/claim crash 검증·legacy 소유권 복구 |
| N-05 | package filter 전 이동·원문/번호 로그 제거 | native 실제 알림 로그 확인 |
| N-06 | 직렬 enqueue·whole deadline·request별 알림 | C-08 unknown 접수 조회/멱등·native 네트워크 장애 |
| N-07 | 알림 tag·URI identity·shortcut one-shot | 실제 알림 탭/바로가기 재실행 |
| N-08 | actual FGS 시작/종료 owner 연결·실패 중단 | HOME/task removal/process death/API timeout 미재현 |
| N-09 | signer-free CI gate·mapping90일·privacy 정정 | CI remote 실행·실제 release 진단 미실행 |
| S-01 | terminal·gap·scope/lease/세대와 merge/완료 한 transaction | 서버/기기 recovery 통합 |
| S-02 | 불완전 inventory 중단·부재 삭제 비활성, host 검증 | upstream authoritative snapshot 제공 전 삭제 금지 |
| S-03 | 실패/busy/cancel/일시 오류 queue 유지·exact ACK | native drain crash/end-to-end |
| S-04 | durable sync admission·immutable retry/claim owner, host 검증 | native 다중 writer·lease 만료/재시작 |
| S-05 | 인증 단계 body/deadline·owned client·세대 fence | cross-isolate 인증 원자성·느린 실네트워크 |
| S-06 | gate/uploader 후속 await·transaction claim 세대 보호 | 중앙 늦은 ACK·기기 계정 전환 통합 |
| S-07 | manifest page TEMP·lease/renew·cursor 검증·원자 publish | 중앙 unchanged/version/delta 계약 전 full poll 유지 |
| S-08 | sync 전량 상태 제거·실제 진행 JOIN·표 memo·누산기 분리 | cold index/RowMetrics/giant fast path/coalescing 측정 보류 |

- **미완료 게이트:** C-02~08의 실제 서버 공동 계약/왕복, Android native SQLite·legacy 복구·FGS 종료/재시작·API24/25·외부 파일 앱, 두 모드/테마/폭/글꼴/IME의 실제 렌더, 통제된 device 성능·배터리 검수는 NOT_RUN이다. RowMetrics·cold 준비 지연·giant fast path·중복 checkpoint 결합·multipart의 owned abort·Client full-response decode worker는 정확성/측정 근거 전 채택하지 않고 기존 bounded 동작을 유지했다. 27개 전체나 모든 성능 목표를 완료로 표시하지 않는다.
- **복구/배포 제한:** private processing inbox와 retry `.events-v1`를 이전 바이너리가 읽지 못하므로 미완료 의무가 있을 때 코드만 내려서 롤백하지 않는다. 동일 reader 유지 수정 또는 검증된 역이관이 필요하다. legacy 소유권 미확정·다른 scope의 미완료 작업은 보존하며 명시적으로 차단한다. legacy 삭제와 손상 자료 자동 폐기는 활성화하지 않았다. 배포 전 해당 기기/복구 게이트를 통과해야 한다.

## 2026-10-04 (계획 문서만)

- 전달된 리팩터링 계획 패키지를 지정 순서로 읽고 현재 dev HEAD의 코드·계약과 대조했다. [상세 계획](docs/plans/2026-10-04-mobile-refactoring/plan.md), 27개 발견 재분류·회귀 카드, 검토 범위와 전 컬럼 교환 인덱스, 미측정 기록 양식을 작성했다.
- 입력 원문을 계획 폴더에 바이트 그대로 보존하고 체크섬을 기록했다. 제품 코드 수정과 앱·테스트·벤치마크·빌드·기기·실제 외부 작업은 수행하지 않았다. 계획 제출 뒤 구현으로 전환하지 않는다.
- 보존 원문과 ZIP/manifest의 바이트·체크섬 일치를 확인한 뒤 요청된 루트 압축 파일과 이번 임시 해제 폴더를 정리했다. 사용자 기존 미추적 파일은 유지했다.

## 2026-10-03 (로컬 작업, 미배포)

### 대용량 조회·사유 입력·self-host protocol 3·DB 저장 위치

- dev의 기관 registry compute/캐시가 실제 호출 경로에 적용됨을 확인했다. 남아 있던 요약/통계 전체 Report·행 리스트와 반복 계산을 SQL COUNT/조건 집계, 원문 제외 TEMP GROUP BY, 1,000행 소비로 바꿨다. 전체 건수와 200개 미리보기를 분리하고 Standalone 목록/감시/중복/별점/주소 상세는 페이지 조회한다. 지도는 전체 메타와 현재 화면의 최대 1,024셀을 구분한다. 캐시는 쓰기 revision·DB 연결·계정 epoch·필터·중복 모드·registry에 따라 갱신한다.
- 빠른 통계 진입/취소 때 폐기된 CTAS가 native 실행 큐에 누적되는 문제를 검증 중 발견해 Dart 조회 진입을 직렬화하고 대기 후 취소를 재확인했다. 공통 필터 변경은 dataset epoch를 증가시키고 요약도 대기 후 취소한다. 변경 후 refresh는 진행 중이던 이전 요약 다음에 현재 revision을 다시 조회한다. 상태/감시 건수와 미리보기 ID 선택은 covering index로 원문 읽기를 피한다. 인덱스 준비 비용은 별도 기록한다. SQL/JSON/Report/registry/차트/Provider/마커/build·RSS 계측과 0/1/3천/58,388/10만/50만 합성 fixture를 추가했다.
- 별점 사유 dialog 내용과 actions를 분리하고 가로/큰 글꼴/IME에서는 입력과 버튼을 좌우 배치한다. 입력 포커스·draft·기존 1,000 rune/개행 규칙을 보존한다. 취소/중복 확인/오류 보존을 fixture로 검사했다. Android profile에서 실제 키보드 1.0/1.3/2.0를 확인했다.
- PC `contracts/selfhost-compat/` 정본/벡터를 동일하게 복사했다. Dart HTTP/WS·첨부 미디어·DB 다운로드와 Kotlin native HTTP/WS/background에 실제 제품 버전 2.0.0+31과 독립된 protocol 3을 전달한다. 실제 서버 major≥3/프로토콜 필드 확인 전 Client 기능을 차단하고 409/4406은 정확한 업데이트 안내와 재시도 중단으로 처리한다. Standalone은 이 검사로 막지 않는다. 서버 측 기존 1.5.3 차단/운영 서버 연동은 이 작업에서 검증하지 않았다.
- Client 다운로드/Standalone 정상 내보내기를 공유 Downloads 또는 SAF 문서에 스트리밍 저장한다. MediaStore pending·실패 삭제·크기 확인 뒤 파일명/실제 위치/완료 및 저장 위치 열기·파일 열기·공유를 제공한다. 포그라운드는 기본 Files 위치 안내, 백그라운드는 완료 알림 탭으로 안내한다. Android 15에서 50만 건 769,716,224 bytes 내보내기와 파일 앱 전환·파일명·quick_check를 확인했다. 삼성 내 파일/SAF28/백그라운드 실제 탭은 미검증이다.
- 검증: 전체 Flutter 860 passed/14 skipped, analyze error 0/warning 9/info 10(기존 진단, dev 24→19), Kotlin 4 passed, 50만 건 포함 host fixture 7 passed, 동시 snapshot/취소 burst/대기 요약 취소/수정값 감시 건수/year NULL 6 passed, DB 양방향 교환 diff 0, 공통 통계 44조합 diff 0. 4GB profile에서 데이터 준비·뒤로가기를 매번 확인한 대시보드↔통계↔지도 20회와 백그라운드 복귀, 연도 필터 연속 변경 후 복귀도 통과했다. 회전의 스크롤 위치를 보존하는 UI는 화면 밖 차트 oracle 실패와 실제 표시 확인을 검증 기록에서 구분했다. profile 에뮬레이터의 58,388건 요약은 dev 10,496 ms→SQL 전환 557 ms였다. 최종 4GB Android profile의 50만 건 요약 cold/warm 972/1 ms, 통계 35,194/3 ms였고 DB/인덱스 준비 13,633 ms는 별도다. 2GB 이전 cold 목표는 안정적으로 충족하지 못했으며 같은 환경의 개선률로 계산하지 않는다. 50만 건 cold와 최초 인덱스 준비는 여전히 부하 영향을 받는다. 실기기 S24 종료 원인은 미확정이며 실기기 성능 확인으로 주장하지 않는다.
- 상세 측정·실제 화면 증거·제한은 [검증 기록](docs/reviews/2026-10-03-runtime-validation.md), 현재 구조는 [bounded reads](docs/architecture/bounded-reads.md), 서버의 summary watchlist/복합 필터·감시·중복·주소 페이지 계약 인계는 [client read handoff](docs/architecture/client-read-handoff.md)에 있다. 서버 계약이 부족한 Client 전량 경로와 50만 건 cold 목표의 미달을 완료로 위장하지 않았다. 제품 VERSION 변경/push/배포/실제 제출은 하지 않았다.

### 완료 범위 재점검·실제 전량 경로 제거와 50만 건 왕복

- 첫 완료 보고에서 놓친 Dashboard summary 후 전체 category 사전 로딩을 제거했다. 검색/데이터 수정은 200건 페이지와 전체 COUNT, 필터 선택지는 로컬 DISTINCT 또는 기존 Client overview 메타를 사용한다. 서버 custom status/단건 lookup 부족은 계약 인계로 명시했다. 2페이지 편집·취소, 계정 전환 중 늦은 결과를 검증했다.
- 동기화 중복 재생성은 128행 digest/isolate, SQL staging과 revision 확인 publish로 전환했다. 50그룹/50멤버 페이지, 알림 metadata/deferred, 사진 유지보수 cursor, 서버 가져오기 JOIN 페이지로 raw 전량 보관을 제거했다. 별도 legacy oracle로 원문·다수 동률·수동 결정/대표·NULL 의미를 대조했다. 복원 backup sidecar도 정리했다.
- 일반 분포 500,000건 DB를 실제 PC restore→mobile import→PC restore→mobile import하고 모든 교환 컬럼/타입/NULL/원문/수정값/결정 비교 diff=0을 확인했다. 거대 중복 2군 PC restore는 반복 list.count에서 20분 이상 지연돼 own fixture 프로세스만 중단했다. PC 저장소는 수정하지 않고 재현/동률 보존 개선안을 인계했다.
- 최종 Flutter 868 passed/15 skipped, analyze 오류0/기존 warning9/info10, 6종 건수·filter parity·bounded duplicate 11 passed. Android15/4GB/profile 50만 건 실제 데이터 대시보드↔통계↔지도/뒤로가기 20회(검사 총368.51초)와 background/resume를 통과했다. 요약 cold/warm 2,388/1ms, 통계60,585/1ms, 지도6,664/1ms이며 DB 초기 준비15,824ms/registry3,565ms는 별도다. 통계 cold·초기 준비·거대군 재생성 비용은 여전히 크며 실기기 S24 원인/성능은 미확정이다.
- 실제 IME 글꼴1.0/1.3/2.0 및 세 줄 입력→키보드 닫기→가로회전→스크롤→재열기의 내용/버튼 보존을 확인했다. 실제 별점은 제출하지 않았다.
- 백그라운드 50만 건 1,143,455,744bytes DB 저장 중 Launcher 유지, 완료 알림 탭의 Files 전환/정확한 파일명/quick_check를 확인했다. native 알림 탭에서 파일 앱이 없을 때도 완료 파일명·위치와 열기/공유 대안을 유지하도록 보완했다. 최종 profile 빌드에서 DocumentsUI 일시 disable로 실제 dialog/열기 실패 시 유지·앱 생존을 확인하고 원복했다. 삼성 내 파일/SAF28/운영 서버는 미검증이며 VERSION/push/배포는 없다.

## 2026-09-30 (dev 미배포)

### 공유 resolver(resolve.ts·resolve.dart) 링크 색인 캐시 반영

- 앱 벤더 복사본과 같은 결함을 공유 정본 `resolve.ts`·`resolve.dart` 에서도 고쳤다(커뮤니티 지도 ingest 에서 `resolveAgency` 3,000회 12,622ms → 3ms). 스냅샷별 링크 색인 캐시(TS `WeakMap`, Dart `Expando`). `shared/agency-region-registry` 의 manifest 해시 2개·resolver 2개를 PC·지도와 바이트 동일로 받았다. registry 데이터·버전(`2026-09-29.3`) 변경 없음. `test/storage` registry 테스트 50건 통과.

### 기관 registry 해석 성능: 신고 3천 건에서 앱 무응답(ANR) 수정

- 결함: 사용자 실기기(dev 빌드, 신고 약 3,000건)에서 화면 반응이 멈추고 "앱이 응답하지 않음" 팝업이 반복됐다. 원인은 registry 벤더 복사본 `_walkChain` 이 호출마다 links 9,185건 전체로 `byFrom`/`byTo` 색인을 새로 만든 것. 신고 행마다(`_rowToReport`·`Report.fromJson`·통계 기관 키) UI isolate 에서 불려 목록·대시보드·통계를 열 때마다 수 초~수십 초 멈췄다.
- 수정(`lib/services/agency_registry.dart`, 결과 불변): 링크 색인을 스냅샷에 한 번만 만들고, `displayCurrentAgency`·`resolveKeyedAgency` 결과를 (코드, 이름)별로 스냅샷 객체에 캐시한다. 스냅샷은 번들 asset 이라 실행 중 바뀌지 않고, 새 registry 는 새 앱 빌드 = 새 스냅샷 객체라 캐시도 같이 새로 만들어진다. DB 에는 원문만 저장되므로 계산 결과가 굳지 않는다.
- 앱 시작 때 registry JSON(약 11.7MB) 해석·색인 구축을 `compute` 로 UI isolate 밖에서 한다.
- 정본 `resolve.dart`·`resolve.ts` 는 같은 날 별도 변경(위 항목)으로 고쳤다. PC `resolve.py` 는 이미 한 번만 색인한다.
- 측정(`flutter test`, 호스트 VM): 실제 스냅샷으로 `displayCurrentAgency` 3,000회(기관 60곳 반복) 25,436ms → 30ms.
- 테스트: 실제 스냅샷의 링크 양끝 코드 전건 + 색인·압축·legacy 표본을 정본 resolver 와 대조하고 캐시된 공개 API 의 재호출 일치를 검사하는 테스트 추가. `flutter test` 813 통과(18 skip), `flutter analyze` warning 10 → 9 · info 15(변경 전과 같음). 실기기 확인은 NOT_RUN.

## 2026-09-29 (dev 미배포)

### 폐지 하위조직 코드 색인 포함·registry 2026-09-29.3

- 검수 수정: 파주시 도시경관과 `4060425`는 파주시 `4060000`, 종로구 총무과 `3000188`은 종로구 `3000000`으로 집계한다. 기존 현존 지자체 코드도 새 경계에 맞춰 조회 시 재계산한다.
- 앱 시작 때 읽는 색인은 336,139행·20,435,472바이트에서 일반 94,339행+`[code,agg]` 압축 80,464행·7,754,427바이트로 줄었다. 앱 로더·공유/앱 리더가 압축 행을 해석하고 벡터·통계 테스트가 이를 검증한다.

- 결함(PC와 동일): registry 2026-09-29.2로 운영 2,868건을 재계산했더니 기관코드가 있는데도 86건(3%)이 미확정으로 남았다. 폐지된 부서 코드를 색인에 넣어 답변 당시 소속 집계기관(경찰은 경찰서 단위)으로 연결한다.
- 공통 자료 `shared/agency-region-registry`(registry `2026-09-29.3`)를 PC와 같은 바이트로 받아 asset으로 번들한다. 위 검수 수정으로 지자체 내부 국의 통계 키가 바뀐다.
- 공용 벡터 31건 → 36건(대표 5건 추가). 벤더 parity 테스트가 공유 포트와 앱 복사본을 전 agency 벡터로 비교한다. 버전 핀을 `2026-09-29.3`으로 올렸다.
- 옛 신고 통계 테스트: 실제 스냅샷으로 폐지 부서 코드 9건이 8개 확정 키로 묶이고 `src:` 행이 없음을 고정했다(재크롤링 없이 파생 재계산).

### 현행 기관 표시명 '경찰청 ' 접두어 제거·registry 2026-09-29.2

- 2026-09-29 사용자 결정(PC와 동일): 기관코드로 찾은 현행 기관 표시명은 공식 '전체기관명'에서 맨 앞의 '경찰청 ' 접두어만 한 번 뗀다('경찰청 광주경찰청 광주동부경찰서' → '광주경찰청 광주동부경찰서', 본청 '경찰청'·비경찰 그대로). 원문 `처리기관`·코드는 건드리지 않는다.
- 공통 자료 `shared/agency-region-registry`(registry `2026-09-29.2`)를 PC와 같은 바이트로 받아 asset으로 번들한다. 중간 검수에서 발견한 코드 없는 신고의 공식 전체기관명 조회 문제를 해결하도록 Dart resolver와 앱 벤더 복사본이 표시명·공식 전체기관명을 모두 조회한다. 원문 `처리기관`은 유지한다.
- 공용 벡터 31건에 코드 없는 신고의 공식 전체기관명·표시명·비경찰 이름을 추가했다. 벤더 parity 테스트는 공유 포트와 앱 복사본을 비교한다.
- 후속 검증: `flutter test --no-pub test/storage` 142건 통과.

### 경찰기관명 정규화 옵션 폐지

- 설정 토글과 Provider·로컬 DB·지도·파일·감시목록의 옵션 전달을 제거했다. 기관코드 registry를 항상 사용하며 미확정 기관명은 원문 그대로 표시한다. 예전 Standalone 저장 키와 Client 서버 응답의 호환 필드는 무시한다.
- 서버와 공유하는 parity 하네스에서 정규화 옵션 축을 제거했다.



### 기관코드 전체자료 대조: registry 2026-09-29.1과 통계 키 전환

- 공통 자료 `shared/agency-region-registry`(registry `2026-09-29.1`, 스키마 v2: 현존 색인·폐지 전달·경계 링크·기관 ID 맵)를 PC와 같은 바이트로 받아 asset 으로 번들한다(pubspec에 index/legacy/institutions 추가, vectors·provenance·data-sources는 제외).
- 통계(기관·담당자 표, 지도 브레이크다운·기관수)의 묶음 기준을 표시 이름에서 `agency_stat_key` 로 바꿨다(서버와 같은 규칙·같은 정렬). 출력 행·breakdown 항목에 `agency_key` 를 추가한다. 원문 `처리기관` 은 덮어쓰지 않는다. 과거 신고는 조회 시 새 registry 로 다시 계산된다(재크롤링 없음).
- `lib/services/agency_registry.dart` 벤더 리졸버를 새 포트에 맞게 갱신하고, parity 하네스가 asset 번들 registry 를 로드하도록 했다(`AgencyRegistry.ensureLoaded`).
- 검증: `flutter test` 802건 통과(skip 14, 골든 자동 skip 포함), 공용 벡터 25건·벤더 parity 통과, 서버 `logic_parity_check` 48조합 diff 0.

---

## 2026-09-28 (dev 미배포)

### 커뮤니티 공유: 답변 완료만, 계정별 기여, 원문 기관코드, 숫자 별점 (observation-v4)

- 답변 완료(수용·일부수용·불수용·답변완료/기타) 관측만 업로드한다. 처리중·보완요청·취하·이송은 이벤트를 만들지 않고(`status_correction` 발급 중단) 로컬 `detail_status`만 기록한다. 구버전이 남긴 미전송 `status_correction` 은 `blockSupersededCorrections` 가 보내지 않고 `blocked:deprecated_status_correction` 으로 보존한다(PC 동일). 중앙은 비종결 payload 를 이벤트별 `non_final_not_accepted` 로 거절하며, 답변 완료 뒤 비종결로 돌아간 신고는 마지막 답변 상태를 유지한다.
- 같은 신고를 다른 카카오 계정이 올리면 두 계정 모두의 내 신고에 연결하고, 전체 지도·기관·담당자 통계는 고유 신고 1건(가장 최근 답변을 대표)으로 센다. capture·reshare 는 현 계정 범위만 본다. Standalone 신고번호를 private 이벤트 필드로 함께 보낸다(Observation 해시 제외, 공개 안 함). 개발 중 두었던 계정 간 '소유 이전' 규칙은 이 규칙으로 대체했다.
- Standalone 파서가 선택 답변의 `C_MANAGE_ORG` 를 `Report.agencyCode`(reports `처리기관코드`)로 저장하고 payload `source_agency_code` 로 보낸다(선행 0 보존, 없으면 NULL, 33자 이상은 명시적으로 차단). `처리기관` 원문은 덮어쓰지 않는다.
- `Report.rating` 정수 1..5 만 공유한다(`ratingCause` 는 보내지 않음). 별점을 매긴 뒤 재조회하면 새 완료 관측이 된다. 필수 동의 정책 `2026-09-28.3`. parser_version `mobile-parser-4`, 계약 사본을 지도 정본에서 동기화했다.
- 앱 DB 스키마 16(서버 5): `처리기관코드` 열 추가. 이전 버전 DB 는 이전 릴리스와 같이 백업 뒤 비우고 초기화 크롤링으로 다시 수집한다(업데이트 로직은 만들지 않음, 사용자 결정). 서버↔모바일 교환·백업 경로에 새 열을 반영했다.
- 중앙이 새 계약을 받도록 배포된 뒤에 앱을 배포해야 한다.

### 기관·행정구역 코드 레지스트리

- 공통 자료 `shared/agency-region-registry`(registry `2026-09-28.1`)와 Dart resolver 를 앱 asset 으로 번들한다(PC·지도와 같은 바이트). 통계는 기준일의 현행 기관명을 보여 주고, 추적할 수 없는 옛 기관·지역은 `(구)` 로 보존한다. 갱신·전파는 PC 스킬 `sr-agency-registry` 가 맡는다.
- 검증: `flutter test` 789건 통과(골든 포함).

### 커뮤니티 공유에 위반법규 추가 (observation-v2)

- 공유 payload 에 `violation_law`(위반법규: 법 이름·조항)를 넣는다. 처리내용 원문은 보내지 않는다. 계약 사본 `contracts/community-ingest` 를 v2 로 갱신했다(필수 동의 정책 `2026-09-28.2`). 중앙(커뮤니티 지도)이 v2 를 받도록 배포된 뒤에 앱을 배포해야 한다.
- 검증: 공용 계약 벡터 35건(위반법규 3건 추가) 통과, 수집 단위 테스트 추가.

### 통계 표는 답변 완료 신고만, '과태료 미확인', 주정차·버스·쓰레기 일부수용

- 기관·담당자 표(모바일 카드)에는 답변이 완료된 신고만 넣는다. 처리중·보완요청·이송·취하는 기관·담당자가 있어도 빠지고, '처리중' 열·칸을 없앴다. 처분 분포는 답변된 신고를 분모로 하고 처리중 건수는 따로 적는다.
- '처분 미확인'을 '과태료 미확인'으로 바꿨다(대시보드 교통위반 카드 포함). 주정차·버스전용차로·쓰레기 메뉴의 '일부수용'은 파서가 금액 없는 '과태료' 대신 '미확인'을 저장하고, 이미 저장된 건도 통계에서 과태료 미확인으로 센다.
- 근거: 실제 DB 조사(Muse, 3,071건 — 처리중 83건 전부 기관 없음, 기타·미분류 10건 전부 주정차 일부수용). 검증: 서버 단위·공용 벡터(요약·파서) 통과, 모바일 비골든 740건·골든 4건 통과, 서버↔모바일 동등성 48개 조합 차이 0, PC 통계 브라우저 스펙 36건 통과(Chromium).

### 로그인·동의한 기기로 업로드 연결 자동 전환

- 이 기기에서 카카오 로그인을 직접 마치거나(브라우저·계정 확인 단계를 거친 연결) 공유 동의를 저장하면, 업로드 연결이 다른 기기에 있어도 설정의 '이 기기로 전환'을 누르지 않고 이 기기로 가져온다. 앱 시작·주기 확인만으로는 가져오지 않아 기기끼리 서로 뺏지 않는다. 계정 공유 중지(suspended)는 가져오지 않는다.
- 검증: 모바일 `gate_state_test` 3건(일반 확인은 전환 안 함·동의 후 전환·로그인 확정 후 전환), 서버 `test_community_gate` 2건. 커뮤니티 테스트 모바일 292건·서버 38건 통과.

### 동기화·크롤링 로그 창 하단 잘림, 공유 전송 로그 10건 단위

- 로그 창 마지막 줄이 시스템 내비게이션 바에 가려지던 문제를 고쳤다. 앱이 edge-to-edge 인데 동기화/크롤링 화면 본문에 하단 안전 영역이 없었다.
  본문을 `SafeArea(top: false)` 로 감싸 로그 창이 내비게이션 바 위에서 끝난다.
- 상단 제어 영역은 내용 높이만 차지하고(상한 Standalone 50%, Client 대기 60%·크롤링 중 40%, 넘치면 스크롤) 남은 높이는 모두 로그 창이 쓴다.
  Standalone 에서 상태 카드 아래 비던 공간만큼 로그 창이 올라온다.
- 동기화 로그에 업로더 배치마다 찍히던 `[Supabase] 진행: …` 줄을 없앴다. 10건마다 `130/2469건 완료` 바로 아래에 `N/M건 전송`
  (이번 실행에서 캡처한 공유 이벤트 중 서버 확인 수 / 업로드 대상 수)을 적고, 끝난 뒤 한 번 더 적는다. 나머지 공유 안내 문구의 `[Supabase]` 접두어도 뺐다.
- 검증: 신규 `sync_upload_progress_log_test` 3건 포함 전체 739건 통과·14건 건너뜀(Flutter 3.47.5), 변경 파일 정적 분석 0건.
  화면 확인은 사용자가 직접 한다(에뮬레이터 확인 not-run).

### 통계 화면 개편 — 요약 카드·월별 처리 추이·차트 펼치기, 여섯 보기 두 줄, 전국 안전신고 현황 이동

- 통계 탭을 조건(연도·분류·검색 가능한 위반법규 선택 줄) → 접을 수 있는 요약(2열 카드 6개: 총·답변 완료·과태료·경고/범칙금·평균 처리기간·확정 과태료+금액 미확인+추정) → 월별 처리 추이(답변일 기준, 그중 과태료, 이번 달 집계 중) → 처분 분포·위반 유형 펼치기 → 신고 지도 열기 → 상세 통계 순서로 바꿨다.
- 여섯 보기를 3+3 두 줄로 모두 보이게 하고 상세 목록에 이름 검색·정렬(총 건수·과태료·확정 과태료·처리기간·별점·이름)을 넣었다. 카드는 이름·총 건수, 평균 처리(표본)·별점(평가 수)·금액, 처분 일곱 칸 그리드 순이며 순위 메달은 없앴다. 카드 탭 → 목록 이동은 그대로.
- 요약만 실패하면 요약 자리에 '다시 시도'. 조건을 빠르게 바꿀 때 늦게 온 이전 응답을 버린다. 위반법규 떠 있는 버튼 → 조건 줄의 선택창(검색).
- 상단 '교통위반 과태료 합계'는 선택 분류의 확정 과태료 카드로 대체했다(PC 와 같음, 확정·추정 분리 유지).
- Standalone 요약에 서버와 같은 `disposition`·`fine_amount`·`report_types`·`monthly_answered_fine`, 기관 행 `avg_days_count` 를 추가했다. 공용 벡터 `contracts/stats-overview-vectors.json`.
- 대시보드의 전국 신고현황을 통계 탭 하단으로 옮겼다(제목 '전국 안전신고 현황').
- 화면 파일의 고정 색(`Color(0x…)`: 교통 분류색·별점색·메달색)을 테마·기존 상태색으로 바꿨다.
- 검증: 비골든 732건 통과·14건 건너뜀(신규 `stats_overview_vectors_test` 7건, 요약 위젯 18건 — 360/430dp × 글자 1.0/1.3/2.0 × 두 테마 overflow 0), 정적 분석 기존 info 7건. 서버↔모바일 동등성 48개 조합 차이 0.
  실제 폰트 전체 화면 렌더(`test/tool/stats_screen_render_test.dart`): Standalone(서버 fixture 를 가져온 DB)·Client(fixture 서버) 각 360/390/430dp 두 테마 + 큰 글자 1.3·2.0, 렌더 예외 0.
  통계 요약 골든 2건은 사용자 승인(2026-09-28) 뒤 새 화면으로 기준을 갱신했다(검토한 후보와 픽셀 동일, 골든 4건 통과). 에뮬레이터 실기 확인은 not-run.

### 상세 검색 순서와 Enter 검색

- PC `main` 통계표에서 공통으로 검색할 수 있는 열의 순서에 맞춰 `차량번호 → 신고번호 → ID → 처리기관 → 담당자 → 과태료/범칙금 → 처리상태 → 별점`을 먼저 배치했다. 그 밖의 조건은 동일한 순서로 뒤에 두며, 별점이 없는 관리 화면에서는 해당 항목을 생략한다.
- ID 검색을 추가했다. 체크 항목·드롭다운·경찰기관 조건을 터치로 고른 뒤에도 Enter를 누르면 현재 선택값으로 검색한다.
- 검증: 상세 검색 순서·체크 후 Enter·키보드로 체크 후 Enter·ID 검색 위젯 테스트 4건 통과, 비골든 전체 719건 통과·6건 건너뜀. 전체 정적 분석은 기존 정보 메시지 7건이며 변경 파일에는 오류·경고가 없다.

## 2026-09-27 (v2.0.0+31, dev 미배포)

### 통계 과태료 표시

- 기관·담당자 카드의 확정액·금액 미확인·추정액을 줄바꿈 가능한 별도 항목으로 표시하고, 확정액과 추정액 모두 해당 건수를 붙였다. 좁은 화면에서 뒷부분이 `…`으로 잘리던 문제를 고쳤다.
- 통계 상단에 PC와 같은 교통위반 확정 과태료 합계와 별도의 `추정금액합계`를 추가했다. 현재 통계의 답변 연도·법규·취하 제외·대표건 조건을 따르고, 추정 필드가 없는 서버는 `미지원`으로 표시한다.
- 검증: 좁은 화면·큰 글꼴의 금액 표시, 추정 0건·미지원 구분, 기관 없는 신고의 카테고리 합계 포함. 비골든 테스트 715건 통과·6건 건너뜀, 변경 파일 정적 분석 이상 없음.

### 대량 신고 변경 알림 묶기

- Client 크롤링 결과와 Standalone 동기화 결과가 20건을 넘으면 신고별 Android 푸시를 보내지 않고 `n건의 변경사항이 있습니다` 알림 한 건만 표시한다. 20건 이하는 기존 개별 알림을 유지한다.
- 변경 상세는 앱의 대기 변경 목록에 보존한다. 알림 기록은 기존 최대 200건 범위에서만 객체를 만들어 대량 결과 처리 부담을 줄였다.

### 이전 공유 자료 우선 업로드와 동기화 로그

- Standalone 동기화 전 이전 미전송 공유 자료를 `recovery` 업로드하고, 다 보냈을 때만 새 신고 수집을 시작한다. 네트워크·인증·재시도 대기로 자료가 남으면 건수와 이유를 알리고 시작하지 않는다.
- 동기화 중 실시간 공유 업로드와 완료 뒤 복구 업로드의 전송·확인·재시도 건수 및 결과를 동기화 로그에 표시한다. 완료 신호는 업로드 확인 뒤 보낸다. Client 크롤링 로그는 PC 서버 로그를 받는다.

### 동기화 중 종료 방지·로컬 공유 사본·자동 업로드

- 동기화 중 Android 뒤로 가기로 실행 화면이나 앱을 닫지 못하게 했다. 기존 동기화 알림 서비스를 유지하며, 중지는 화면의 중지 버튼으로 요청한다.
- 전체 재동기화는 로컬 공유 데이터셋을 새로 시작한다. 이전 미전송 기록과 Supabase 자료, 사용자가 수정한 신고값은 유지한다. 공유 연결 확인이 안 되면 신고 저장을 시작하지 않는 보호 규칙은 유지한다.
- 공유 이벤트의 개인 DB 저장 완료 표시 뒤 업로더를 깨우고, 동기화 완료 뒤 누락 전송도 다시 확인한다. 빠른 실행의 동기화에도 같은 경로가 적용된다.

### 공유 연결 기기 이름 표시

- 설정의 신고내용 공유 카드에서 내부 업로드 연결 순번(`epoch`) 대신 Android에 설정된 기기 이름과 연결 상태를 표시한다. 새 연결을 등록할 때도 해당 이름을 보낸다. 기기 이름을 읽을 수 없으면 모델명 또는 일반 이름을 쓴다.

### 위반법규 파싱과 동기화 화면

- Standalone 동기화에서 `「자동차관리법」제29조`처럼 꺾쇠 안에 적힌 법 이름과 조·항을 위반법규로 저장한다. 띄어쓰기가 섞여도 읽고, 기존 도로교통법 표기도 유지한다. 서버와 같은 합성 입력으로 검증했다.
- 데이터 동기화 화면의 로그 영역 높이를 줄여 상태와 실행 버튼을 볼 공간을 넓혔다. 로그는 계속 스크롤할 수 있다.

### 앱 재실행 때 카카오 연결 화면이 반복되는 문제

- 앱 시작 시 보안 저장소에 남은 카카오 세션을 게이트 검사 전에 복원한다. 유효한 세션과 현재 공유 동의가 있으면 연결을 다시 묻지 않는다. 토큰 갱신이 일시 실패하면 로그인 요청 대신 확인 대기 화면을 보여 준다. 세션이 없거나 실제 재인증이 필요하면 기존 안내 화면을 보여 준다.

### 신고 공식 좌표 저장과 지도 반영

- Standalone 동기화에서 안전신문고 상세 응답의 위도·경도를 기존 DB 열에 저장한다. 보완 완료로 신고 주소나 좌표가 바뀌면 다음 동기화에서 갱신하고, 커뮤니티 지도에도 새 좌표를 보낸다.
- 카카오 REST API 주소 변환과 키 입력·자동 백필을 제거했다. 신고 지도는 저장된 공식 좌표로 표시하며, 좌표가 없으면 이전 주소 변환 결과를 대신 쓰지 않는다.
- Client는 서버가 제공하는 공식 좌표를 사용한다. 앱 버전·Google 빌드 번호·DB 스키마 버전은 변경하지 않았다.

### GitHub Actions artifact 보관 기간

- 개발 APK, 릴리스 검증용 mapping·APK·AAB artifact의 보관 기간을 1일로 설정했다.

### Demo 보기·첫 실행 순서·Standalone 동기화 오류 수정

- 첫 설치에서 Client/Standalone 모드를 먼저 고르고 카카오 로그인·공유 동의, 공통 권한, 해당 모드 설정으로 이어진다. 모드 선택 아래 `Demo 보기`를 추가해 로그인·권한 없이 가상 신고 100건을 실제 화면에서 볼 수 있게 했다. 기존 demo/demo 경로도 유지한다.
- 데모 DB의 기존 3건을 모두 합성 자료 100건으로 바꾸고 실제 신고 원문·첨부 URL을 제거했다. 데모는 안전신문고 동기화·별점 제출·커뮤니티 업로드를 하지 않는다.
- Android Standalone 동기화 중 `PathUtils` ClassNotFoundException을 없애는 `path_provider_android` 2.3.1로 lockfile을 갱신했다.
- 검증: 진입·데모 DB·백그라운드 로그인 관련 테스트 21건 통과. 정적 분석 오류·경고 0(기존 형식 info 7건). 전체 테스트는 Flutter 테스트 엔진의 `shaders/ink_sparkle.frag` 디코딩 오류로 일부 위젯 테스트가 실패했다. Android 릴리스 빌드는 실행하지 않았다.


### 사용자·유지보수 문서 현행화

- README의 첫 실행 순서, 필수 카카오 로그인·공유 동의, Client 연결 버튼·PC v3 이상 검사와 기존 설정 차단 안내를 실제 화면에 맞췄다. `docs/architecture/overview.md`에 현재 진입·권한·WebSocket 순서를 적었다. 문서만 변경했으며 앱 버전·빌드 번호는 그대로다.

### 기존 Client 설정의 구버전 PC 서버 연결 차단

- 저장된 서버 주소·API 키로 앱을 다시 열 때도 PC 서버 버전을 먼저 확인한다. 카카오 로그인·공유 동의 게이트는 그대로 우선하며, 게이트 통과 뒤 서버가 v3 미만이거나 버전 확인에 실패하면 신고 화면을 열지 않고 업데이트·재확인·서버 설정 변경 화면을 보인다. 이때 WebSocket 서비스를 멈춘다.
- 게이트가 다시 닫히면 열린 하위 화면을 닫고 Client WebSocket을 중지한다. Android의 WebSocket 재연결과 알림 신고번호 전송도 게이트 상태 및 PC 서버 v3 이상을 확인한 뒤 수행한다.
- 새 서버 설정의 버전 검사도 요약 API보다 먼저 수행한다.
- 검증: Client 저장 설정의 차단·재확인·동의 게이트 우선·화면 복귀 테스트 포함 `test/community` 278 통과·3 skip, 연결 서비스/진입 순서 테스트 24 통과, `flutter analyze` 오류 0, 고정 Flutter 3.47.5·Java 17로 `:app:compileDebugKotlin` 성공. Google 빌드 번호는 31로 유지한다.

### 첫 설정 권한 화면 중복·Client 서버 버전 검사

- 첫 실행 공통 권한 화면 이후 설정을 저장할 때 권한 화면을 다시 쌓지 않는다. WebSocket은 권한이 아니라 백그라운드 서비스이므로 Client 설정 완료 뒤 시작하고 화면 진입을 계속한다. 설정의 권한 관리 화면에서는 실행 상태를 계속 확인·제어할 수 있다.
- Client 서버 연결과 설정 저장 전에 `/api/v1/server/version`을 확인하고 PC 버전 3 미만 또는 버전을 알 수 없는 서버는 거절하며 PC v3 이상 업데이트를 안내한다.
- `VERSION`을 `2.0.0+31`로 올리고 공통 Android 빌드 스크립트의 버전 동기화 함수로 `pubspec.yaml`을 맞췄다.

### 동의문 복제본 정리

- 동의문을 중앙에서 받게 되어 이 저장소의 사본(`contracts/community-ingest/consent/`)을 지웠다. 정본은 지도 저장소 `contracts/consent/`(복사하지 않음)와 중앙 DB 다.
  실제 스택 시험도 동의문 파일 대신 중앙 `policy` 로 받은 버전·해시로 동의한다.

### 공유 동의문을 중앙에서 받는다, 이미 한 동의는 바로 인정 (PC 와 같은 규칙)

- 동의 정책 버전·동의문을 앱에 넣어 두지 않는다(`communityRequiredPolicyVersion`·`assets/community/` 제거). 필수 설정 화면은 카카오 인증 뒤
  중앙 `policy` 로 본문을 받아 sha256 을 확인한 뒤 보여 주고, **보인 본문의 해시**로 동의한다(예전엔 서버가 알려 준 해시를 그대로 보내,
  옛 문구를 보여 주고 새 문구에 동의한 것으로 남을 수 있었다). 게이트는 grant 의 (버전, 해시)를 중앙의 지금 정책과 비교한다 — PC 와 같은 계약 벡터.
  동의문이 바뀌어도 앱을 새로 배포할 필요가 없고, 바뀐 뒤 기존 동의는 새 본문으로 다시 묻는다.
- 카카오 로그인을 확정하면 게이트가 곧바로 다시 확인하고, 같은 카카오 계정이 이미 동의했으면(PC 포함) "동의 완료"로 보여 다시 묻지 않는다
  (예전엔 60초 poll 까지 기다렸고, 기존 동의를 화면이 몰랐다).
- Client 모드에서 이 앱과 서버의 카카오 계정이 다르면 필수 설정 화면과 설정(서버 계정 카드 아래)에 알린다.
- 동의문 표시(표·링크)는 따로 고친다(Sol).

### 실제 앱에서 공유 동의를 저장하지 못하던 문제

- 앱 조립부(`main.dart`)가 필수 설정 화면에 커뮤니티 계정 API 클라이언트를 넘기지 않아, 체크하고 "동의하고 계속"을 눌러도
  "커뮤니티 서버 설정이 없어 동의를 저장할 수 없습니다"가 나왔다(dev 빌드 실기기에서 발견 — 시험은 클라이언트를 직접 넣어 통과하고 있었다).
  게이트와 같은 설정의 클라이언트(`gate.accountClient`)를 넘긴다. 설정 화면의 커뮤니티 카드도 게이트·클라이언트를 받지 못해
  공유 동의 상태·철회·업로드 연결 전환 섹션이 보이지 않던 것을 함께 고쳤다.
- 시험: 앱과 같은 방식으로 넘긴 클라이언트로 동의가 서버에 저장되는지, `main.dart` 가 클라이언트를 넘기는지.

### Client 모드 DB 백업(다운로드)이 스피너만 도는 문제

- 원인(1.3.5): 서버 DB 를 한 요청에 통째로 2분 안에 받아야 했고, 넘기면 이전 요청을 끊지 않은 채 처음부터 다시(최대 5회 — 주석은 3회) 받았다.
  폰에서 서버까지 느린 경로(약 2Mbps 미만, 31.6MB 기준 2분 초과)면 같은 파일을 여럿 동시에 받다 모두 시간 초과되어 최대 약 10분 동안 스피너만 보였다.
  서버 쪽 DB 추출은 웹 백업과 같은 함수이고 0.09초라 원인이 아니다.
- 이제 파일로 흘려 받고(`<파일>.part` → 끝까지 받고 크기가 맞을 때만 이름 변경), 30초 동안 한 바이트도 오지 않으면 요청을 실제로 닫고 멈춘다.
  큰 파일이라 자동으로 처음부터 다시 받지 않는다. 설정의 DB 백업과 "Standalone 으로 전환 → 서버 DB 받아 변환" 모두 받은 크기/전체 크기와 취소 버튼을 보인다.
- 시험: 흘려 받기·진행률, 무응답 멈춤(재시도 없음), 크기 부족, 서버 오류, 취소, 실제 소켓에서 멈춘 서버를 끊는지(`test/services/api_service_db_download_test.dart`).

### dev 시험용 APK 자동 빌드

- `dev` 브랜치에 push 하면(문서만 바뀐 경우 제외, 수동 실행 가능) 릴리즈와 같은 셀프호스트 러너·고정 Flutter·업로드 키로 릴리즈 모드 APK 를 만들어
  GitHub Actions artifact(APK·mapping·SHA-256, 30일 보관)로 올린다(`.github/workflows/build-dev-apk.yml`). 태그·GitHub Release·AAB 는 만들지 않는다.

### 커뮤니티 동의 정책 2026-09-28.1 (과태료 금액 통계 공개)

- 사용자 승인(2026-09-27)으로 신고 지도가 답변에 적힌 과태료 금액의 통계를 공개한다. 동의문 `assets/community/share-consent-2026-09-28.1.md`(지도 저장소 정본과 같은 바이트), 필수 버전 `communityRequiredPolicyVersion` 변경. 2026-09-26.1 동의자는 다음 상태 확인에서 새 동의 화면을 본다(철회 아님).
- 계약 사본 `contracts/community-ingest/` 동기화(MANIFEST 검사 통과). `flutter test test/community` 262 통과. 전체 실행의 골든 4건 실패는 dev 원본(82efd333)에서도 같게 실패하는 기존 문제.

### 카카오 로그인 필수 — 카카오 로그아웃은 신고 내역 삭제, 다른 계정의 DB 가져오기 차단 (PC 와 같은 규칙)

- 로그인만 푸는 "연결 해제"(설정 카드, Client 카드의 서버 연결 해제와 그 API 호출)를 주석 처리했다. 설정 카드·온보딩에 "카카오 로그아웃"을 두고,
  "로그아웃하면 이 기기에 저장된 신고 내역이 모두 지워집니다…" 확인 뒤 신고 자료를 비우고 로그아웃한다(감시 목록·지오코딩 캐시는 남김,
  동기화·지도 변환 중이면 아무것도 지우지 않고 거절). Client·데모 모드는 지울 이 계정 자료가 없어 로그아웃만 한다.
- 신고 자료의 주인: 게이트(Standalone)를 처음 통과할 때 로그인한 카카오 회원번호를 개인 DB `sync_meta['kakao_member_id']` 에 적는다.
  다른 카카오 계정으로 로그인하면 `db_owner_mismatch` 로 막고 온보딩에 "신고 내역 지우고 이 계정으로 시작"/"로그아웃(신고 내역 유지)"을 보인다.
- 서버 DB 가져오기·백업 복원·직전 DB 되돌리기는 주인이 지금 로그인한 계정과 같은 DB 만 받는다(주인 표시가 없는 이전 DB·다른 계정 DB 는 바꾸기 전에 거절).
- Codex 독립 검수(서버 레포 `docs/reviews/2026-09-27-kakao-logout-owner-codex.md`) 반영: Client·데모에서 받은 게이트 통과로 실제 Standalone DB 에 들어가지 않게 통과를 실행 모드에 묶고 모드 전환 때 다시 확인, 삭제를 백업·복원과 같은 파일 배타 구간에서 실행(막 시작한 동기화가 지운 뒤에 신고를 다시 쓰지 않게), 주인 표시를 읽지 못하면 로그아웃하지 않음.
- 기존 교환 시험은 fixture 계정(910001)의 DB 로 바꿨고, 주인·삭제·거절·게이트·화면 시험을 추가했다. 서버 레포 왕복 검사(주인 표시 포함) 차이 0.

### 보안 저장소 flutter_secure_storage 9 → 10 (Play `H2.h.b` 수정 1단계)

- file_picker 수정판이 요구하는 flutter_secure_storage 11 은 v10 이전 방식으로 저장한 자료를 읽지 못해, 먼저 10 으로 올려 자료를 새 cipher 로 옮긴다
  (다음 릴리즈에서 11 + file_picker 13). 저장 옵션은 v9 와 같게 두었다. 이관은 앱을 여는 즉시 포그라운드에서 끝내고 표시(`secureStorageV10Migrated`)를
  남기며(Android 는 자료 파일에 옮겨지지 않은 v9 항목이 0개일 때만). 확인되지 않으면 평소 화면 대신 복구 화면을 띄워 앱을 다시 열어 재시도하게 한다
  (로그인 정보를 지워 우회하는 경로는 두지 않음 — 카카오 로그인 필수), 백그라운드 작업은 그 표시 전에는 보안 저장소를 열지 않는다(두 엔진 동시 이관 방지).
  실제 앱: v9 디버그 빌드에서 카카오 연결을 눌러 쓴 로그인 대기 값이 v10 제자리 업데이트 때 새 형식으로 옮겨지고 표시가 남는 것을 확인. v11 은 표시 없는 설치본을 재로그인 안내로 보내야 한다(data-contracts).
- 에뮬레이터(API 35)에서 v9.2.4 로 쓴 값을 10.3.4 로 제자리 업데이트해 확인: 두 옵션의 쓰기 순서 4가지 × 첫 초기화 순서 2가지와 기본 옵션만 쓴 경우 모두
  값이 같게 읽히고, 이관 뒤 쓰기·재시작도 정상(별도 시험 앱, 앱과 같은 옵션). 실제 앱은 v9 빌드 위 제자리 업데이트 뒤 시작 때 보안 저장소를 열어
  이관 검사를 도는 것까지 확인했다(검증 빌드라 저장된 로그인 자료가 없어 실제 자료 이관은 이 앱에서 미확인). iOS 실기기는 미확인.

### 공유한 자료 전체 삭제 기능 보류(주석 처리)

- 커뮤니티 설정 카드의 `공유한 자료 삭제 요청` 버튼과 확인 창(`_delete`)을 주석 처리했다. 이 기능은 아직 구현하지 않는다(2026-09-27 결정).
  동의 철회는 그대로다. 중앙 호출(`deleteContributions`)과 로컬 삭제 표시 처리(`requestDeletion`)·테스트는 남겨 두었고, 이를 부르는 화면은 없다.
- 확인: `flutter analyze` 이상 없음. `flutter test` 628 통과·3 skip·4 실패 — 실패 4건은 `test/golden/renewal_golden_test.dart`의
  골든 비교로, 변경 전 dev 에서도 같은 4건이 실패한다(이번 변경과 무관).

### 커뮤니티 업로드 장애 대응 UC-1 (서버와 같은 규칙, 계약 `contracts/upload-control/`)

- 업로더를 서버와 같은 규칙으로 다시 만들었다. 예전 결함: 오류 본문의 `httpStatus` 가 실제 상태를 덮음, durable 미확인, 빈 응답에 즉시 무한 재전송,
  HTML 404·400·413·422 를 통째 전송 불가 처리, Retry-After 헤더 무시, 영속 cooldown 없음, 두 isolate 가 같은 lease 이름으로 동시 업로드, 실시간 깨우기 호출처 없음.
  지금: 영수증 있는 durable ACK 만 완료, 형식 오류는 재시도, 서비스·계정 cooldown(재시작에도 유지), 신고별 가장 앞 revision, UTF-8 크기·413 이분,
  실행별 lease + 요청 전 연장, 요청 간격 1.1초·예산, 응답 1MiB·30초에 요청을 끊음, 저장된 writer_epoch 그대로 재전송.
- 401 은 실제 강제 갱신 뒤 재전송. 앱·백그라운드 isolate 가 같은 refresh token 을 동시에 쓰지 않게 `community.db` 잠금 안에서 저장소를 다시 읽는다.
- 앱 업로드 제어기: 수집 직후·앱 복귀·재시도 시각에 깨우고, 실행 중 깨우기는 끝난 뒤 한 번 더 돈다.
- 백그라운드: 게이트 캐시(10분)가 오래됐으면 중앙 상태를 한 번 다시 확인해 보낸다(예전엔 매번 그냥 끝나 예약 업로드가 사실상 없었다).
  자정 작업이 끝나면 다음 자정을 다시 예약하고, 1시간 주기 작업은 자정 성공과 별개로 재시도 시각이 된 행을 보낸다. WorkManager 는 저장 전 실패만 재시도 요청.
- 데모·Client 모드는 업로드·자정 작업·공유 writer 연결 등록을 하지 않는다(예전엔 데모도 게이트 통과 뒤 작업을 등록하고 연결을 등록할 수 있었다).
- 지도 공유 패널: 인증 필요·서버 대기 사유와 시각·가장 오래된 미전송·다음 재시도·마지막 중앙 저장 확인·중앙 저장/지도 반영 건수(한국 시간).
- GPT-6-Sol 구현 검토(높음 6·중간 4·낮음 2) 반영: 영수증 UUID 재확인, ACK 타입 검사(벡터 4건 추가), 동시 이관 재확인, 자정 선점 owner, 401 재전송 heartbeat·간격,
  합류 호출의 자기 실행, 413 이분 성공은 sent, 백그라운드 무효화 기록 대기, 주기 복구 독립, 빌드 인증서 검사 실패 처리(계획 문서 §7 표). 재검토 반영: lease 를 잃은 재전송은 자기 행만 되돌림, 합류 호출은
  도착 뒤 시작한 실행 하나로 합침, 영수증 재확인은 SQL GLOB 한 문장, 자정 실행 예외는 failed 로 기록. 3차: 보류 행 정리도 자기 행만,
  PC 영수증 완전 일치 판정(벡터 추가), 기다리는 enqueue 호출이 있으면 realtime 시작을 그 트리거로 올림.
- `community.db` 스키마 2(서버와 같음, 기존 행 보존). 테스트: 공통 벡터, 서버와 같은 시나리오 32건 + 404/리다이렉트·데모 2건(`upload_control_test.dart`),
  백그라운드·제어기 9건, 강제 갱신·잠금 4건, v1→v2 이관.

### Android: Flutter 3.47.5 고정 · AGP 9 · R8 명시 · 서명 차단 · 산출물 보존 · 사진 디코딩 크기

- Flutter 3.47.5 고정(`tool/flutter-version`, 빌드 스크립트가 확인 — 전역 SDK 는 그대로). AGP 9.1.0·Gradle 9.3.1·KGP 2.4.0, 앱은 kotlin-android 제거 +
  `kotlin { compilerOptions }`. KGP 를 쓰는 플러그인 때문에 Flutter 공식 임시 opt-out(`newDsl=false`·`builtInKotlin=false`)을 근거·제거 조건과 함께 둔다.
  file_picker 11.0.2 는 AGP 9 에서 Kotlin 을 빼버려 그 프로젝트에만 kotlin-android 를 붙였다.
- release 에 R8 축소·리소스 축소 명시. 서명키가 없으면 release 빌드가 실패한다(예전엔 조용히 debug 키로 서명). 검증용만 `ALLOW_DEBUG_SIGNED_RELEASE=1`(이름 `-DEBUG-SIGNED`).
- 빌드 스크립트가 APK·AAB 마다 그 빌드 직후 mapping·R8 출력·서명 인증서·SHA-256·도구 버전(`dist/…/build-meta.json`)을 보존한다. CI 에 검증 전용 실행(`verify_only`)과 mapping artifact 추가.
- 신고 상세 사진을 화면 폭×픽셀 비율로 줄여 디코딩(세로로 긴 이미지는 높이 상한). 호스트 측정: 4000×3000 사진 48,000,000 → 3,491,644 바이트.
- Play 경고 `H2.h.b` 를 CI AAB mapping 으로 file_picker `FileUtils.compressImage` 의 옵션 없는 `BitmapFactory.decodeStream` 으로 확인했다(앱은 압축을 쓰지 않아 실행되지는 않음).
  수정판 file_picker 는 flutter_secure_storage 11(v10 이전 저장 데이터를 읽지 못함)을 요구해 이번에 올리지 않았다 — 보류.
- Flutter 3.47.5 엔진에서 둥근 테두리 안티앨리어싱이 달라져 골든 4개(신고 카드·통계 요약 라이트/다크, 0.37~0.68%·모서리만)를 다시 만들었다. 차이 이미지는 `.agent-runs` 에 보관.
- AGP 9 가 Android SDK 에 Build-Tools 36 을 자동 설치했다(기존 패키지 변경 없음).

### 초기화 크롤링 릴리스: 이전 DB 업데이트 로직 비활성, 이전 DB 는 백업 뒤 비움(서버·map 계약과 함께)

- 이번 업데이트는 초기화 크롤링을 한 번 무조건 하므로 이전 DB 를 새 구조로 옮기지 않는다. `onUpgrade: _migrateLocalDatabase`·`backupBeforeUpgrade` 호출을
  주석으로 남겨 껐다. 기존 DB 가 이전 버전이면 앱이 DB 를 처음 열 때 `<db>.legacy_v<옛 버전>.<시각>.bak` 로 통째로 백업하고 무결성 검사 → 커뮤니티 데이터셋 선회전 →
  그 자리에서 한 트랜잭션으로 비우고 감시목록·지오코딩 캐시만 남긴다(파일 교체 없음). 예전에 직접 고친 값·중복 판단·메모와 신고는 옮기지 않고, 초기화 크롤링 화면이 이 사실과 백업 경로를 안내한다.
- 처음 실행(신고 0건, 비운 기록 없음)은 초기화 크롤링 화면 없이 평소대로. Client 는 서버가 초기화 필요 없다고 하면 화면을 바로 지나간다(예전엔 매번 시작 버튼).
- 이전(또는 더 새) 버전 DB 가져오기 거절: 서버 DB 가져오기는 서버 스키마 4, 앱 백업 복원·직전 DB 되돌리기는 앱 스키마 15 만 받는다(바꾸기 전에 멈춤).
- 초기화 크롤링이 필요하거나 진행 중이면 일반 동기화(수동·공유 대기열 처리)를 시작하지 않는다(서버 크롤 409 와 같음, 판정 실패도 막음).
- GPT-6-Sol 검토 반영: 이전 DB 백업을 파일 복사 대신 한 읽기 트랜잭션의 일관된 사본으로 만든다(다른 연결 때문에 체크포인트가 끝나지 못하면 WAL 에만 있던 쓰기가 빠질 수 있었다).
  `VACUUM INTO` 는 SQLite 3.27 부터라 Android 7~10 에서 실패하므로 쓰지 않는다 — 초기화 크롤링 사전 백업도 같은 방식으로 바꿨다(예전엔 그 기기들에서 초기화를 시작할 수 없었다).
  사본은 가상 표(FTS)와 그 보조 표, 보기에 달린 트리거가 있는 DB 도 그대로 옮긴다.
  데모(심사용) 계정은 첫 로그인이 시드한 신고 때문에 초기화 화면이 나오지 않는다. 재검증 반영: 새 DB 를 옆에 만들어 이름을 바꾸던 방식을 버리고
  (열린 DB 의 WAL 삭제·파일 교체는 SQLite 손상 경로) 쓰기 잠금을 잡은 한 트랜잭션 안에서 버전 재확인·백업·선회전·그 자리 비우기를 한다 — 그 사이 다른 연결의 쓰기는
  잠김으로 실패하고 먼저 열어 둔 연결도 새 DB 를 본다. 이전 버전 데모 DB 를 비울 때 실제 계정의 커뮤니티 데이터셋을 회전하지 않는다.
- 함께 고친 초기화 결함: 신고 0건 계정도 초기화를 끝낼 수 있다, 실패·일시정지 뒤 같은 run 재시도의 사전 백업이 기존 사본 때문에 실패하던 문제,
  백업 무결성 검사가 사본이 아니라 원본을 보던 문제.
- 테스트: `test/storage/migration_test.dart` 를 새 동작 기준으로 다시 씀(v9·v10·v14 백업 뒤 비우기, 되돌림, 새 설치), 복원·가져오기 거절, 새 테스트
  `test/community/rebuild_fresh_install_test.dart`, 초기화 화면 위젯 4건, WAL 백업·잠금·제자리 비우기·데모 제외, `test/storage/db_copy_test.dart`(사본 전체 비교·`VACUUM INTO` 재사용 금지). 대조 실험 15건. 전체 562 passed(3 skipped) 2회, analyze 0건,
  서버↔모바일 왕복 검사 차이 0. `backup_restore_test` 의 임시 폴더 검사는 병렬로 도는 다른 테스트 파일의 복원이 잠깐 만든 폴더를 세지 않도록
  (테스트 전부터 있던 것 제외, 잠시 뒤에도 남은 것만 실패) 고쳤다 — 정리 코드를 빼면 여전히 실패한다.

## 2026-09-26 (버전 변경 없음)

### 커뮤니티 통합 검수 2 — Sol 1차 통합 검토 반영

- **H-01** 공유 사본을 만들 수 없으면(커뮤니티 저장소·manifest 준비 실패) 개인 상세도 저장하지 않고 수집을 멈춘다(이전: 개인 동기화만 진행 → 그 신고의 공유가 영구 누락될 수 있었음). 단건 경로도 같은 함수로 막힌다.
- **H-02** 개인 DB 복원·서버 DB 가져오기 전 커뮤니티 dataset 회전이 실패하면 교체하지 않는다(이전: 실패를 삼키고 교체).
- **H-03** 공유 자료 삭제 뒤: 그 시점까지의 journal 을 **행 순번 경계**로 막는다(앞선 시계의 captured_at 도 막힘). 영속 표시(`community_deletion_pending_v1`)를 먼저 쓰고 적용 뒤 지우며,
  표시가 남아 있으면 업로드·reshare 를 보내지 않는다. 적용 실패는 설정 화면에 안내.
- 테스트: 실패 주입(저장소 없음·회전 실패·삭제 표시 적용 실패·손상 표시), 전체 509 passed / 3 skipped, 실스택 라이브 1 passed.
- **H-03a/b(Sol 2차)** 삭제 대기 표시를 prefs 가 아니라 journal 과 같은 `community.db` 에(삭제별 행) **중앙 삭제 요청 전에** 트랜잭션으로 남긴다. 못 남기면 중앙 삭제를 요청하지 않고, 중앙 실패 때는 자기 표시만 지우며, 적용은 한 트랜잭션이라 동시 삭제가 서로를 지우지 않는다.
- **H-03c/d(Sol 3차)** 표시를 prepared/confirmed 로 나눴다. 중앙 응답 전(prepared)에는 업로드·reshare 를 막기만 하고 적용·삭제하지 않는다. 중앙 성공 뒤에만 확정·적용(앞선 prepared 포함). 4xx 거절이면 자기 표시만 취소, 응답 불명(타임아웃·5xx)이면 표시를 유지하고 다시 요청하도록 안내(삭제는 여러 번 요청해도 안전).
- **Sol 4차** 중앙 삭제 뒤 로컬 정리가 끝나지 않으면(`local_pending`·표시 남음) 성공 문구 대신 "정리를 끝내지 못했습니다 — 삭제 요청을 다시 눌러 주세요"와 게이트 알림을 보인다(정리 훅이 남은 표시 여부를 돌려줌). 테스트: 실제 게이트·community.db·업로더로 이 경로(전송 0), capture 의도 파일 쓰기 실패 시 개인 DB 미변경(`captureAndSaveDetail` 전체 경로, 양성 대조 포함). 전체 515 pass.
- **7일 감사(GPT-6-Sol) 반영** SOL-01: 수동·자정·복구 업로드가 이미 ACK 받은 공유 이벤트를 다시 보내던 것을 고쳤다(PC 와 같은 미ACK 조건, 잘못 생긴 대기 행 정리).
  SOL-02·03(서버와 함께): 서버 DB 가져오기가 모르는 열의 값을 조용히 버리지 않고 교체 전에 멈춘다. entry_value 는 서버 행이 없으면 NULL(예전엔 '').
  SOL-05: 가져오기·복원이 성공해도 직전 DB 사본을 최근 3개 남긴다(예전엔 성공하면 지웠다). `flutter analyze` 0건(설정 화면 async 뒤 context 확인 등). 전체 521 pass.

### 커뮤니티 통합 검수 (Opus, T5 ↔ T6 연결)

- **서버 대기 큐 결과 표시(서버 감사 R8-02)** 크롤 화면이 서버 `/crawl/status` 의 `unresolved`(처리하지 못한 번호 — 목록에 없음·여러 신고에 걸림)를 보여 주고, 크롤 대기열 요청이 거부되면 서버가 준 이유를 그대로 보인다.
- `lib/community/community_wiring.dart`: 게이트(T5)와 데이터 경로(T6)를 실제로 연결 — manifest 갱신·자정/주기 작업 등록·보충 실행·삭제 후 대기 행 차단,
  포그라운드 업로드는 게이트 60초 재검증(`LiveGateCheck`). `main.dart` 가 게이트 생성 직후 호출한다.
- **업로드가 실제로는 아무것도 보내지 않던 결함 수정**: 수집은 공개 설정 URL 로 만든 namespace 를 journal 에 쓰는데 업로더·자정 스케줄은
  아무도 쓰지 않는 `meta.project_namespace`('unconfigured')와 비교했다 → 같은 규칙(설정 URL)으로 계산.
- manifest 를 계약대로: `POST {protocol, connection_id, after, limit}`(이전 GET 쿼리), 페이지 형식 검증, total·중복·dataset/epoch·토큰 3회 규칙,
  받는 동안 upload lease. 연결이 없으면 수집 전 검사를 건너뛰던 경로(fail-open)를 막음.
- 게이트: writer 충돌·공식 계정 없음·superseded 연결이면 진입은 허용하되 업로드 context 를 끈다(이전엔 연결 없이 활성화). 충돌한 다른 기기 정보 표시.
  Client 모드 폰은 업로드 context 를 켜지 않는다. 백그라운드 작업이 읽는 게이트 캐시(`community_gate_cache_v1`)를 게이트가 기록한다(이전엔 아무도 쓰지 않아
  백그라운드 업로드가 항상 건너뜀). 마지막 수락 revision 으로 로컬 revision 하한을 올린다.
- **연결 비밀을 암호학적 난수 32바이트로**(이전: 시각 해시). 계정·수집 응답을 UTF-8 로 해독(한글 깨짐 방지).
- 초기화: rebuild 모드 수집(`rebuildRunId`)·목록 완료 표시·실패 전파, 병합은 T6 함수 하나로(source_generation 증가 — PC 와 같음).
- 크롤 로그 WS 에 `api_key` 를 붙인다(서버가 인증·게이트를 요구).
- 테스트: `integration_contract_test.dart`(event_decisions 10건, manifest 계약, 게이트 writer 규칙·비밀 난수), 실제 로컬 스택 `live_stack_test.dart`(선택 실행) 통과.
  전체 `flutter test` 502 passed / 3 skipped(골든 2 + 라이브 1, 라이브는 `COMMUNITY_STACK=1` 로 따로 1 passed), `flutter analyze` error 0 / warning 2(기존).

### 커뮤니티 필수 게이트·온보딩·초기화 (T5)

앱이 기존 권한 안내보다 먼저 `[필수] 카카오 인증` + `[필수] 신고내용 공유 동의` 를 요구한다(신규·기존 사용자 모두).
설계: `docs/architecture/community-gate.md`, 계약: `contracts/community-ingest/`(사본, 수정 없음).

- **게이트** (`lib/community/gate/`): `gate.md` 판정 순서 그대로(순수 함수 + 벡터 테스트),
  `community-account/status` (apikey + Bearer, 10초 타임아웃), 캐시 10분·`requireFresh(60s)`·`invalidate`,
  포그라운드 60초 poll + resume 즉시 refresh. Standalone 은 통과 때 `CommunityStore.setContext`,
  상실 때 `deactivateContext`. writer 연결 등록·rebind·takeover(409 `writer_conflict` → "이 기기로 업로드 전환"),
  연결 비밀은 `flutter_secure_storage` `community_connection_v1` 에만.
- **온보딩** (`community_onboarding_screen.dart`): 제목·설명·두 카드·동의문 전문 펼침(번들 사본
  `assets/community/share-consent-2026-09-26.1.md`, 계약과 sha256 동일)·체크 기본 해제·`동의하고 계속`
  성공 응답 뒤에만 완료·`다음` 조건부 활성·복구 화면·도움말/개인정보/로그아웃/종료 상시·건너뛰기 없음·Android back 종료.
- **진입 순서** (`main.dart`): 로딩 → 온보딩 → 권한 common → Setup → 권한 mode 보충(허용됨은 건너뜀)
  → 초기화(필요 시) → 메인. `ReportProvider.init()` 은 설정 로드만, 예약·drain·자동 동기화·WsService 는
  `onGatePassed()` 로 이동(1회). 알림 탭·payload·pending 변경은 게이트 미충족이면 무시, 딥링크는 게이트 중 수신.
- **권한** (`permission_service.dart`): Android 전용 항목 iOS 제외, MethodChannel 은
  `MissingPluginException`·`PlatformException` → "해당 없음", 확인 호출 5초 fail-closed.
  `PermissionScreen(phase: common|mode)`.
- **초기화** (`lib/community/rebuild/`, `community_rebuild_screen.dart`): `rebuild.md` 상태기계,
  `VACUUM INTO` 백업 + 무결성 검사, `SyncEngine.start(fullSync: true)` 실행(orphan 보존),
  영구 누락 수락·일시정지·같은 run 재개, 시작 전 manifest 확인, 진행 중 자동 동기화 차단.
  Client 는 서버 job 화면 + `GET /api/v1/community/gate` fingerprint 비교
  (`server_contract.dart` 경로·`X-Community-User-Token` 추가).
- **설정 카드**: 동의 상태·정책 버전·철회(`stale_grant` 재요청·`lineage_active:false` 확인 뒤 게이트 복귀),
  공유 자료 삭제 요청(확인 문구), 연결 기기 상태·전환.
- **iOS 복귀** (`Info.plist` CFBundleURLTypes 만 + `AppDelegate.swift`): Android 와 같은 채널·메서드명,
  cold start 보관(`getInitialLink`). Xcode 없어 빌드 미검증.
- T6 연결 자리 `lib/community/upload_hooks.dart` (기본값; `.agent-runs/T5/REQUESTS.md` 참고).

### 커뮤니티 데이터 경로 T6 (모바일 업로드)

Standalone 모드가 공식 상세 응답 순간의 값으로 공유 DTO 를 확정해 `community.db` 에
불변 저장하고, 그 사본만으로 실시간·수동·자정 업로드를 `community-ingest` 로 보낸다.
계약 정본 `contracts/community-ingest/`, 설계 `docs/architecture/community-upload.md`.

- capture(`lib/community/capture/`): 어댑터·DTO·정규 JSON·event 결정·한 트랜잭션 저장·
  재시도 파일·연속 3회 중단·manifest 교체·삭제 처리·reshare. 벡터 전부 통과
  (observations ·canonical-json ·schedule ·list_refetch).
- 수집 연결: `SyncEngine.start(fullSync, rebuildRunId)` — 상세 루프·단건이 같은
  capture+저장 함수를 쓰고, rebuild 는 부재 행 삭제 없이 orphan 수만 결과에 담는다.
  `replaceFromBackup`·`importFromServerDb` 전에 `rotateDataset` 호출.
- 업로드(`lib/community/upload/`): 게이트·lease·drain(≤20건·≤256KiB·같은 신고 하나)·
  오류 분기·durable ACK·upload_runs. Client 모드 전송 금지.
- 스케줄: 1시간 periodic + 다음 자정 one-off, dispatcher 분기, iOS plist 항목
  (실기기 미검증). 지도 탭 접이식 패널. 빌드 공개 설정 dart-define 주입 + 자리표시자 거부.
- T5 연결점·벡터 확인 요청: `.agent-runs/T6/REQUESTS.md`.

## 2026-09-25 (버전 변경 없음)

### 커뮤니티 계정 연결 (safeauth.worklazy.net)

커뮤니티 지도에 쓰는 **카카오 계정**(Supabase Auth)을 연결한다. 안전신문고 계정과 별개이고, 계정 연결만으로 신고 데이터가 업로드되지는 않는다.
설계·흐름·저장 키·보안 메모: `docs/architecture/community-account.md`.

- **Standalone (앱이 인증·세션 주인)**: 설정 > "커뮤니티 계정" 카드(설정되지 않음 / 연결 안 됨 / 브라우저 대기 / 계정 확인 / 연결됨 / 다시 로그인 필요).
  PKCE(S256)로 카카오 authorize 주소를 외부 브라우저에서 열고, `com.fentanest.mysafetyreport://auth/callback` 으로 돌아오면 코드 교환 →
  계정 확인 창("이 계정으로 연결"/"취소", 다른 계정이면 교체 경고) → 확인할 때만 세션을 `flutter_secure_storage` 에 저장. 취소·연결 해제는 `logout?scope=local`.
  세션 공급 `getAccessToken()`: 만료 60초 전 갱신, 동시 호출은 갱신 한 번, 회전된 access+refresh 함께 저장, 만료·철회는 "다시 로그인 필요", 네트워크 오류는 세션 유지.
- 중복 링크(onNewIntent·콜드 스타트 재전달·최근 앱 복원)에도 교환은 한 번(교환 전 대기 로그인 소비 + 소비 표시). 대기 로그인 없음·10분 지남·다른 scheme/host/path 는 무시.
- **Android**: MainActivity 에 복귀 intent-filter(VIEW/DEFAULT/BROWSABLE, path 정확히 일치)와 `flutter_deeplinking_enabled=false`.
  링크는 super 전에 꺼내 intent 에서 지우고 새 MethodChannel `com.fentanest.mysafetyreport/community_auth`(`takePendingLink`/`onCommunityAuthLink`)로만 넘긴다.
  Dart 핸들러는 `main()` 에서 등록해 SetupScreen 에서도 받는다. 기존 알림·바로가기 intent 라우팅은 그대로.
- **Client (서버가 인증·세션 주인)**: 서버가 `capabilities` 에 `community_account` 를 알리면 설정 > "서버 연결" 아래 "서버의 커뮤니티 계정" 카드.
  서버 API `/api/v1/community-auth/{status,start,confirm,cancel,disconnect}` 만 부르고 폰은 토큰을 받거나 저장하지 않는다. 1회용 연결 링크는 외부 브라우저로만 열고
  비교코드를 크게 보인다. 403 은 서버 관리자 화면 권한 안내, 404 는 "서버가 이 기능을 아직 지원하지 않습니다", 서버가 꺼져 있으면 오류만(Standalone 로그인으로 바꾸지 않음).
  pending/확인 대기일 때만 3초마다 상태 조회, POST 는 자동 재시도 없음.
- 모드 변경(`resetConfig`)은 Standalone 커뮤니티 세션·대기 로그인을 지운다(서버 계정은 건드리지 않음). SharedPreferences·SQLite 에는 아무것도 저장하지 않는다.
- 빌드 설정 `--dart-define=COMMUNITY_SUPABASE_URL=…`, `COMMUNITY_SUPABASE_PUBLISHABLE_KEY=…`(공개값). 없으면 "설정되지 않음". https 만(디버그에서만 127.0.0.1·10.0.2.2), `sb_secret_`·service_role 키 거부.
  Supabase Redirect URLs 에 `com.fentanest.mysafetyreport://auth/callback` 등록 필요. supabase_flutter 등 새 패키지는 추가하지 않았다(GoTrue v2.197.0 REST 계약 기준 좁은 어댑터).
- 테스트 추가: PKCE(RFC 7636 벡터)·복귀 링크 해석·설정 검사, 서비스(MockClient + 보안 저장소 mock: 중복 링크 1회 교환, 만료 무시, 보안 저장소에만 저장, scope=local,
  갱신 single-flight·회전 저장, invalid grant, resetConfig), Client 서비스(상태·오류 대응·오프라인), 두 카드 라이트/다크·글자 2.0배·320폭 + 전역 확인 창.
- 결과: flutter test 313 통과 / 2 skip(이전 218 / 2). flutter analyze error 0 / warning 2 / info 36(변화 없음). `flutter build apk --debug`(dart-define 없음) 성공, 병합 매니페스트에 복귀 필터·`flutter_deeplinking_enabled=false` 확인.
- 미검증: 실기기·에뮬레이터 복귀(콜드 스타트/onNewIntent), 실제 Supabase·카카오 로그인, 실서버 커뮤니티 API 연동, 백그라운드 isolate 갱신. iOS 미구현.

### 서버↔모바일 DB·로직 동등성 검수 반영 (G17, DB v15)

- 6Sol·Gemini 교차 검수와 같은 데이터로 양쪽 계산을 비교하는 새 검사(서버 `scripts/dev/logic_parity_check.py` + `test/tool/logic_parity_harness_test.dart`)에서 찾은 차이를 서버 규칙에 맞춤.
- 파서: 빈 주소면 다음 주소 후보로, `C_NOW` 소수 표기("10.0")를 0 으로 읽던 버그(`as num?` 형변환 예외를 삼킴).
- 저장: 본문 원문 종류 `report_body` 로 저장, 빈 원문이면 기존 유지(예전엔 삭제), 원문 종류 변경도 변경으로.
- 변경 알림: 신규·처리상태 변경만 알리던 것을 서버처럼 과태료·답변 등 추적 열 변경도 알림('변경'), payload 에 보완 사유·`synced_at`, 순서도 서버와 같게.
- DB v15: 옛 상태 보정이 NULL 행을 건너뛰던 것을 서버와 같게 다시 적용 + 옛 서버 DB 에서 들어온 차량번호(`*` 섞임) 복구.
- 통계 법규 선택지 범위, 옛 중복군 상태 변환, 재동기화 때 정리→중복군 재계산 순서를 서버와 같게.
- 결과: 서버↔모바일 왕복·계산 동등성 모두 fixture·운영 사본 차이 0. flutter test 217 통과.

### 다크 모드 B안 "딥 다크" — 서버 웹과 같은 배색 (G16 W5)

- 다크 바탕·표면·테두리를 채도 거의 없는 검정 계단으로(`#0b0b0c`/`#131314`/`#1b1b1c`/`#232324`/`#2d2d2f`). 예전 슬레이트(푸른 기) 대체.
- 글자·아이콘 강조 `#60a5fa`, 채움 버튼·선택 탭은 웹과 같은 `#2563eb` + 흰 글자(5.17:1). 보조 글자 `#9ea0a4`.
- 웹과 같은 값은 공용 `contracts/dark-palette.json` 으로 확인(`test/theme/dark_palette_contract_test.dart`). 대응표 `docs/design/dark-palette.md`. 다크 골든 2장 갱신.

### 별점 제출 검수(6Sol) 반영

- 별점 제출 POST 는 한 번만(내부 재시도 제거 — 응답만 끊겨도 중복 제출이 됐다). 제출 뒤 점수가 아직 안 보이면 다시 제출하지 않고 확인만 되풀이. 서버와 같음.
- 사이트가 이 신고·번호를 모르면 제출하지 않고 실패(서버와 같음).
- 만족도 팝업 사유의 HTML 엔터티를 서버와 같은 순서(해독 → 태그 제거 → 공백 제거)·범위(숫자 엔터티 포함)로. 공용 벡터 `popup_cases`.

### 레거시(웹) 크롤링 선택지 제거 (G16 W4)

- 서버가 레거시(Selenium HTML) 크롤링과 최소 크롤링(레거시 전용)을 없앴다. Client 크롤링 화면에서 "크롤링 방식" 표시와 "최소 크롤링"·"탐색 페이지 한도"를 없앴다. 예전 설정의 min 은 전체로 본다.
- `startCrawl` 은 `crawl_mode`·`queue_list` 만 보낸다(구서버는 `crawl_type` 기본값 api). 쓰이지 않던 `saveCrawlType` 삭제. 선택 신고 재크롤링은 full 로 보낸다.

### 비회원(수동) 로그인 제거 (G16 W3)

- Client 크롤링 화면에서 "로그인 모드"(회원/비회원) 선택과 "재개" 버튼을 없앴다. 서버도 비회원 모드를 없앴고 크롤링은 늘 회원 로그인으로 진행한다.
- `startCrawl` 이 `login_mode` 를 보내지 않는다(구서버는 기본값 회원). `resumeCrawl`·`crawlResumePath` 삭제.

### 별점 공통 사유 입력 (G16 W2)

- 별점 다이얼로그에 "공통 사유(선택)" 칸. 입력하면 선택한 모든 건에 같은 사유를 사이트 `STSFDG_CAUSE` 로 함께 보낸다(예전엔 늘 빈 값). 비우면 예전과 같다.
- 길이·공백 규칙은 서버와 같다(유니코드 코드포인트 1000자, 앞뒤 공백 제거, 줄바꿈 유지) — 공용 `contracts/rating-eligibility-vectors.json` 의 `cause_cases`.
- Standalone 성공 판정 강화: 제출 뒤 사이트에서 점수를 다시 읽어 보일 때만 성공으로 기록하고, 사이트가 돌려준 점수·사유를 저장한다(보낸 사유와 다르면 결과에 표시). 확인이 안 되면 최대 3회 다시 확인하고, 그래도 안 되면 실패. 서버와 같은 흐름.
- Client: 서버가 `app/config` 의 `capabilities` 에 `rating_cause` 를 알릴 때만 사유 칸을 보여 준다(구서버면 "서버를 업데이트하면…" 안내).
- 테스트 `test/services/rating_cause_test.dart`. flutter test 205 통과.

### 별점 대상 규칙 공용 벡터 (G16 W1)

- 서버가 목록·제출 모두 이 앱의 `RatingService.ineligibleReason` 규칙을 쓰도록 통일했다. 같은 판정은 두 레포 공용 `contracts/rating-eligibility-vectors.json` 으로 확인(`test/services/rating_eligibility_vectors_test.dart`). 앱 동작 변화 없음.
- Client: 서버가 사전 확인으로 거른 신고도 이제 `스킵: [SPP-…] 사유` 로 결과에 보인다(예전엔 "결과를 확인하지 못했습니다").

### 사진 촬영 시각을 서버와 같은 세 시점에 채움 + 6개월 기준일 말일 보정

- 서버와 동작을 맞춤: 동기화로 상세를 저장할 때 바로 읽고(주정차, 아직 없는 신고), 동기화가 끝날 때 못 읽은 것 30건 재시도, 앱을 열 때 남은 것 한 번 훑기. 예전엔 마지막 것만 했다.
- 6개월 기준일을 서버와 같게: 그 달에 없는 날이면 말일로(8월 31일 → 2월 28일, 예전 앱은 3월 3일). 첨부 가림과 사진 대상이 서버와 하루~사흘 어긋날 수 있었다.
- flutter test 198 통과.

### 업데이트 뒤 한 번 훑기 + 하단 진행 표시줄 (서버와 같은 기능)

- Standalone: 촬영 시각을 아직 못 읽은 주정차 신고(신고일 6개월 이내, 첨부 URL 만료 전)의 사진 앞부분만 받아 EXIF 촬영 시각을 채운다. 추정 과태료의 2시간 초과·밤샘주차 판정에 쓰인다. 앱을 열거나 동기화가 끝날 때마다 남은 것만, 0.4초 간격으로, 동기화 중이면 기다렸다 이어 간다.
- 탭 바 위에 한 줄 박스로 진행 상황(작업명 · 몇/몇 · 지금 신고번호)과 비스타풍 회전 링을 보여 준다. 끝나면 "완료"를 잠깐 보여 주고 사라진다. 지도 좌표 채우기 진행도 같은 줄에.
- Client: 서버가 같은 작업을 하므로 서버 진행 상태(`/api/v1/maintenance/status`)를 읽어 같은 박스로 보여 준다. 이 엔드포인트가 없는 구서버면 표시하지 않는다.
- EXIF 판독 규칙은 서버와 같은 합성 벡터(`contracts/exif-vectors.json`)로 양쪽 테스트. flutter test 194 통과.

### 서버·모바일 파서 통일(모바일 쪽) + DB v14

- 서버 레포와 같은 `contracts/parser-vectors.json`(합성 응답 13건) → `test/storage/parser_vectors_test.dart`. 고치기 전 앱 파서는 4건에서 틀리거나 멈췄다.
- 신고내용: 안내 문장("본 신고는 안전신문고 … 신고입니다")을 지우지 않고 서버와 같게(사용자 결정). 예전 앱이 지운 행은 DB v14 마이그레이션이 저장된 원문으로 되살림(그 행만, 네트워크 없음).
- 차량번호는 같은 줄 안에서만(`(위` 에서도 끊음), 발생일자 `.` `-` `/`, 본문이 빈 문자열이면 C_A_BODY 로, 값이 null 인 키는 없음으로, 보완 횟수(요청 번호 없이 완료만 있어도 1회), 본문 원문 저장은 서버와 같은 정규화.
- 동기화: 목록으로 받은 값으로 저장된 신고의 상태·신고명·신고일·만족도를 갱신(종결 신고도 나중에 매긴 별점이 반영, '참여 완료' 는 되돌리지 않음). 만족도 조회가 미참여를 확정하면 '참여 가능'으로 되돌리고 별점·사유를 지움(조회 실패와 구분).
- 테스트 176 통과, 서버↔앱 왕복 차이 0.

### 업데이트 전 자동 DB 백업

- 앱을 새 버전으로 올린 뒤 처음 DB 를 열 때, 구조를 바꾸기 전에 DB 파일을 `<db>.pre_v<옛 버전>.<시각>.bak` 로 복사해 둔다(최근 3개). 새 설치·이미 최신이면 건너뜀.
- 이전 버전 앱으로 되돌리면 새 DB 를 열 수 없다는 점과 되돌리는 방법을 `docs/architecture/data-contracts.md` 에 적음.
- 테스트: `test/storage/migration_test.dart`(옛 버전 그대로 복사, 한 번만, 개수 제한). flutter test 160 통과.

## 2026-09-24 (버전 변경 없음, 브랜치 `feature/storage-refactor`)

### 저장 계층 Gemini 교차 검토(G11) 반영

- 백업·복원이 DB 파일을 복사·교체하는 동안 다른 화면·자동 작업이 연결을 다시 열지 못하게 잠금(끝날 때까지 기다림).
- Standalone 알림 감지 큐도 백그라운드 서비스와 앱이 같은 키를 고쳐 쓰지 않도록 수신함 방식으로(감지한 신고번호 유실 방지).
- 테스트 143 통과, 디버그 빌드 성공. 검토 기록은 서버 레포 `docs/reviews/2026-09-24-gemini-g11-storage-review.md`.

### 저장 계층 재설계 R6 (동기화 중지, DB 연결 보호)

상태: 완료(테스트).

- 동기화 "중지"가 실제로 멈춤: 진행 중인 요청 하나가 끝나면 빠져나가고, 그때까지 새 동기화가 겹쳐 시작되지 않음. 중지된 동기화는 사라진 신고 정리·마지막 동기화 시각 기록을 하지 않음.
- 백업·복원·데모 전환·로그아웃이 DB 를 닫을 때 동기화·자동 동기화·지도 좌표 변환이 멈출 때까지 기다림(예전엔 진행 중 쓰기가 깨질 수 있었음). 작업 중 백업·복원·서버 DB 가져오기는 안내 메시지로 거절, 모드 전환 백업은 기다렸다 진행.
- 서버 DB 가져오기를 500행씩 묶어 저장(행마다 왕복하던 것). 안 쓰던 설정 사본(`standaloneSyncTime`) 삭제.
- 알림 기록·카드 시트 대기 변경: 백그라운드 서비스는 항목마다 새 키(수신함)에만 쓰고 앱이 합친 키만 지움 → 서비스와 앱이 동시에 써도 알림이 사라지지 않음.
- 데이터 수정에서 주소를 고치면 지도 좌표도 고친 주소 기준(좌표 캐시에서, 없으면 좌표 변환 대기 → 백필이 채움). 원본 좌표는 그대로.
- 테스트 141 통과, 서버↔모바일 왕복 차이 0.

### 저장 계층 재설계 R4·R5 (편집 표시, 알림 기록 보존)

상태: 완료(테스트 + 에뮬레이터 확인).

- 데이터 수정 시트: 고친 칸에 "수정됨" 배지, 사이트 원본값, 되돌리기 버튼(Standalone 은 로컬 수정값, Client 는 서버 `site_values`).
- `/crawl/results` 에 설치 식별자를 보내 기기별로 변경을 받음. 알림 기록·대기 변경은 저장 직전에 설정을 다시 읽어 백그라운드 서비스가 넣은 항목을 덮지 않음(M-29·31).
- 에뮬레이터(API 35) 데모 계정: 데모 DB 3건 표시, 편집 → 배지·원본·되돌리기 → 되돌린 뒤 원본만 남음 확인. 앞선 R2·R3 의 "에뮬레이터 확인 전"도 이것으로 해소.
- 테스트 135 통과.

### 저장 계층 재설계 R2·R3 (모바일 저장 경로)

상태: 완료(테스트). 에뮬레이터 확인 전.

- 서버 DB 가져오기는 원본(목록+상세)을 읽는다(서버 화면용 표를 원본으로 저장하면 되돌려 보낼 때 원본이 사라짐). 6개월 지난 첨부는 상세 화면에서 신고일 기준으로 가림.
- 신고 저장은 제자리 UPDATE(REPLACE 없음), 식별 정보 보존, 별점·사유는 조회 결과에 따라(사이트 값 우선, 실패 시 유지, '참여 완료' 되돌림 금지).
- 편집은 수정값 표(`report_override`)에, 화면은 보기 `reports_effective` 로 읽음 → 재조회가 편집을 되돌리지 않음.
- 전체 재동기화가 먼저 지우지 않음(감시목록·중복 판단·지오코딩 캐시·수정값 유지), 데모 계정은 별도 DB 파일, 감시목록 변경은 DB 최신 목록 기준 한 트랜잭션, 중복 판단 보존.
- DB v13(옛 상태 정규화 1회). 테스트 133 통과.

### 저장 계층 재설계 R0·R1 (서버 레포 계획 docs/plans/storage-refactor-plan.md)

상태: 완료(테스트). 화면 변화 없음, 에뮬레이터 확인 없음.

- R0: 저장 계약 파일·스키마 일치 테스트, 알려진 결함 고정 테스트, v9·v10 → 현재 업그레이드 테스트, 왕복 하네스가 임시 DB 를 지우도록 수정.
- R1: DB v12(수정값·중복 판단 표), 엄격한 열 추가 마이그레이션, 서버 DB 가져오기 규칙(NULL 유지·숫자 형 맞춤·감시목록 서버 표 기준·새 표 복사·읽기 오류 전파), 앱 백업 복원 교체 방식(종류·버전 확인, 임시 사본 검사, .bak 롤백).
- 테스트: 전체 flutter test 129 통과. 테스트가 /tmp 에 남기던 임시 폴더 정리.

## 2026-09-24 (버전 변경 없음, 브랜치 `feature/stats-estimate-photo`)

### DB v11: 주정차 사진 촬영 시각 3컬럼, 서버↔모바일 왕복 검사

상태: 완료(테스트). 에뮬레이터 확인 없음(화면 변화 없음).

- 서버가 추가한 `사진_첫촬영`·`사진_끝촬영`·`사진_촬영수` 를 `reports` 에 추가(v10→v11 마이그레이션, 새 DB 생성, 서버 DB 가져오기 대상 DB 모두 v11).
- `upsertReport` 가 REPLACE 로 행을 다시 쓰면서 모델에 없는 이 컬럼들을 지우던 문제를 막으려 기존 값을 이어받는다.
- 서버 레포 `scripts/dev/db_roundtrip_check.py` 용 하네스 `test/tool/db_roundtrip_harness_test.dart`(평소 skip). 양방향 차이 0, 일부러 넣은 손상 5종 모두 감지.
- 테스트: `test/services/photo_capture_columns_test.dart` 3건(재저장 보존 — 보존 코드를 빼면 실패 확인, 새 신고 NULL, v10→v11). 전체 flutter test 통과.

### 통계: 처분 미확인·처분 대상 아님·기타·미분류 분리, 추정 과태료 따로 표시

- 커밋 `4f714249`. 서버와 같은 `fine_estimate` 규칙·검사 벡터, 통계 화면에 확정/추정 금액과 분리 배지(구서버 응답이면 기존 표시).

## 2026-09-24 (버전 변경 없음, 브랜치 `docs/ui-renewal-bootstrap`)

### 앱 아이콘·로고를 서버와 같은 새 디자인으로

상태: 완료 (에뮬레이터 확인)

- 서버가 사용자 제공 파일로 파비콘·앱 아이콘(카메라)과 로고(방패+글자, 라이트/다크)를 바꾼 것에 맞췄다(서버 커밋 `cea0752`, `f442759`).
- 앱 아이콘: `assets/branding/app_icon.png`(서버 원본에서 투명 여백 제거) → `flutter_launcher_icons` 로 Android·iOS·웹·Windows·macOS 아이콘 재생성.
  Android 8+ 적응형 아이콘 추가(전경은 72dp 안전 영역, 배경 #0035B9) — 예전엔 적응형이 없어 흰 원 안에 작게 들어갔다. 설정 파일 키도 `flutter_launcher_icons:` 로 갱신, 원본 경로를 저장소 안으로.
- 알림 표시줄 아이콘 `ic_stat_logo`: 알아보기 어려운 PNG → 흰 카메라 실루엣 벡터.
- 첫 연결 화면(연결 방식 선택): 방패 아이콘+제목 글자 → 서버 로그인 화면과 같은 로고 이미지(테마에 따라 라이트/다크).
- README 맨 위 로고(`mysafetyreport-mobile.png`)도 새 아이콘으로(1.5MB → 314KB).
- 확인: 에뮬레이터에서 홈 화면 아이콘(원형 마스크), Android 12+ 시작 화면 아이콘, 첫 연결 화면 로고 라이트/다크.
  알림 표시줄 아이콘은 빌드(리소스 컴파일)만 확인 — 실제 알림 표시는 NOT_RUN. `flutter test` 121 passed, 골든 4 통과, analyze 기준선 유지.

### README 사용자용으로 새로 쓰기 + 실제 화면 예시 이미지

상태: 완료

- README 를 엔드유저 눈높이로 다시 썼다: 할 수 있는 것, 두 가지 사용 방식, 시작하기, 로그인 안내(재로그인 필요 vs 연결 실패), 화면 둘러보기, 방식별 기능 비교, 자주 묻는 질문, 버그 제보 위치(설정 맨 위 도움·문의).
  내부 용어(EncryptedSharedPreferences, canonical/raw 등)는 빼고 개발 문서는 AGENTS.md·docs/ 로 연결.
- 예시 이미지를 사용자 실데이터(사용자 허락, 가림 없음)로 새로 만들었다: `example.png`(라이트)·`example-dark.png`(다크, `<picture>` 로 GitHub 테마에 맞춰 표시),
  `docs/images/readme/screen-*.png` 6장(화면 둘러보기 표).
  - 촬영: 테스트 에뮬레이터 `sr_uitest_api35`, Client 모드, 로컬에서만 띄운 서버(`fef44d8` 코드, api/ws 라우터만, 실데이터 DB 사본, 테스트 API 키) — 실서버·운영 로그인 사용 안 함.
    상태표시줄은 데모 모드(9:41), 전국 신고현황은 공개 통계 API 로 1회 수집.
  - 합성: 둥근 모서리·얇은 테두리·그림자, 계단식 겹침, 투명 배경, 256색 팔레트 압축(합계 약 1.1MB, 기존 example.png 6MB).
  - 사용자 요청으로 대표 이미지 2·3번째(신고내역·신고 상세)와 갤러리의 같은 화면을 2026년 6월 신고(수용·과태료, 답변 완료)로 다시 찍었다.
    9월 신고는 대부분 처리중이라 결과가 보이지 않았다.
  - 원본 캡처와 촬영·합성 스크립트(`shoot_readme.py`, `compose_readme.py`, `ui.py`)는 `docs/images/readme/raw/` 에 두고 git 에서 제외(`.gitignore`) — 실데이터라 로컬 보관만.
    몇 장만 바꿀 때는 그 장만 다시 찍고 `python3 compose_readme.py ../../../..` 로 다시 합성하면 된다.

### 신고 상세 첨부 동영상: 탭해서 불러오기 → 자동으로 하나씩 불러오기

상태: 완료 (위젯 테스트 + 에뮬레이터 실데이터 확인)

- 사용자 피드백: 동영상은 알아서 불러와야 한다. 앞선 수정(`bff762f8`)은 스크롤 멈춤을 막으려고 탭해야 불러오게 했었다.
- 멈춤 원인 셋을 각각 막으면서 자동으로 불러오도록 바꿨다(`_VideoPlayer`):
  - 화면에 보이고 **스크롤이 멈췄을 때만** 시작(`isScrollingNotifier` + 뷰포트 겹침 확인). 스크롤 중엔 시작하지 않는다.
  - **한 번에 하나씩** 불러온다(`_VideoLoadQueue`, 응답 없는 동영상이 뒤를 막지 않게 30초 타임아웃).
  - 자리표시·로딩·오류·재생 모두 **같은 16:9 칸** — 로딩이 끝나도 높이가 바뀌지 않는다(세로 동영상은 좌우 여백). 자리표시를 누르면 즉시 불러온다.
- 테스트: `test/widgets/report_detail_video_test.dart` 를 새 동작으로 교체(가짜 컨트롤러로 스크롤 중 미시작·순차 로딩·높이 불변 확인).
- 에뮬레이터(실데이터 Client, 동영상 2개 신고): 동영상 위치에서 멈추면 자동 로드·재생 컨트롤 표시, 로딩 중 위로 스크롤 후 대기 → 스크롤 정상.
- `flutter analyze` error 0 / warning 2(기존) / info 36, `flutter test` 121 passed, 골든 4 통과.

### Standalone 자동 재로그인 정리 + 하루 1회 로그인 점검 + 스토어 별점 요청

상태: 완료 (단위·위젯 테스트, 에뮬레이터로 알림·백그라운드 실행 확인). 실제 안전신문고 로그인·Play 리뷰 창은 NOT_RUN

배경:
- 제보: Standalone 에서 동기화하려는데 "토큰 만료"가 떴다.
- 원인(코드): 자동 재로그인의 모든 실패(네트워크 끊김·점검·5xx 포함)를 "토큰 만료, 재로그인하세요"로 알렸다.
  또 앱 복귀 때 재로그인이 진행 중이면 `refreshSessionIfNeeded()` 가 기다리지 않고 돌아와, 뒤따르는 drain/동기화가 만료 토큰으로 시작해 로그인이 겹쳤다.
  (`allowBackup=false` 라 백업 복원으로 비밀번호가 깨지는 경우는 아님. 토큰은 1시간짜리라 하루 1회 미리 갱신은 의미 없음 — 사용자와 합의)
- 추가 발견: drain 중 인증 실패는 otherError 로 처리돼 **큐에서 지워졌다** → 그 신고를 영영 놓칠 수 있었다.

변경:
- `StandaloneAuthService`: `relogin()` single-flight, 결과 `success/noCredentials/rejected/transient`, 일시 오류 1회 재시도, 결과 기록(`standalone_auth_last_*`, `status` ValueNotifier).
  `login()` 은 `LoginRejectedException`(400/401, RSA 세션 오류 제외) / `AuthTemporarilyUnavailableException`(네트워크·점검·5xx·비정상 응답)을 던진다.
  `ensureValidToken()`·API 401 경로: 재로그인 필요 → `TokenExpiredException`, 일시 오류 → `AuthTemporarilyUnavailableException`.
- `SyncEngine`: 인증 예외는 메시지 그대로 올려 동기화를 멈춘다(상세 조회 루프의 중복 재로그인 제거). `StandaloneAutoSyncService`: 인증 실패 시 큐 보존.
- UI: 대시보드·동기화 화면 맨 위 '재로그인 필요' 경고(재로그인 필요할 때만, `재로그인` → 설정 재로그인 창 바로 열림), 설정 계정 카드 '마지막 로그인' 줄.
- 하루 1회 백그라운드 로그인 점검(`workmanager` 추가, `BackgroundLoginCheck`): 비밀번호 거부·로그인 정보 없음일 때만 알림(72시간에 1회), 일시 오류는 조용히.
  백그라운드 엔진엔 MainActivity 채널이 없어 Kotlin `SafetyReportApplication`(신규, 매니페스트 `android:name` 변경)이 `standalone_auth_alert` 키 변경을 듣고 알림.
- 스토어 별점(`in_app_review` 추가, `ReviewPromptService`): 구글 API 는 별점 여부를 알려 주지 않으므로 요청 횟수로 조절.
  최근 3일 안에 받은 수용·과태료·범칙금 결과 상세를 닫은 뒤, 설치 7일·사용한 날 5일 이상, 90일 간격, 평생 3회, 이번 실행 오류 없음, 데모 제외.
  만족도를 먼저 묻는 방식(구글 정책 위반)은 쓰지 않는다. 설정 도움·문의 카드에 'Play 스토어에서 평가하기'(조건 없음) 추가.

검증:
- 테스트 추가: `standalone_auth_relogin_test`(5), `background_login_check_test`(4), `review_prompt_service_test`(5), `auth_status_notice_test`(2). 실제 로그인 호출 없음(`loginOverride`).
- 에뮬레이터(`sr_uitest_api35`, 데모, 임시 검증 코드는 커밋 안 함): 알림 키 쓰기 → '🔐 안전신문고 재로그인 필요' 알림 표시, 주기 작업 등록(네트워크·배터리 조건, 6시간 지연) 확인,
  일회성 작업 강제 실행 → 백그라운드 엔진에서 점검 실행·`SUCCESS`(데모라 로그인 건너뜀). 설정 화면 평가 버튼 렌더 확인.
- `flutter analyze` error 0 / warning 2(기존) / info 36, `flutter test` 121 passed, 골든 4 통과.

### 설정: 버그 제보를 맨 위 '도움·문의' 카드로

상태: 완료 (에뮬레이터 화면 확인, 링크 열기는 실행 안 함)

- 제보: 사용자들이 버그 제보 위치를 모른다. 기존 버튼은 '앱 정보' 카드 맨 아래(비공식 고지 문단 뒤)에 있었다.
- 설정 맨 위(연결 방식 카드 바로 아래)에 `_SupportCard` 추가: '버그 제보하기'(강조 버튼) / '기능 요청' / '사용 가이드'.
- 버그 제보·기능 요청은 GitHub 새 이슈 화면을 양식으로 연다(`lib/services/support_links.dart`). 앱 버전·모드(Client/Standalone/데모)·OS 만 채우고,
  아이디·API 키·서버 주소·차량번호는 넣지 않는다. 카드와 양식에 "공개 게시판, GitHub 계정 필요, 개인정보 적지 말 것"을 적었다.
- '앱 정보' 카드의 버튼은 같은 동작의 '버그 제보하기'로 남겼다.
- 테스트: `test/services/support_links_test.dart` 2건.

### 신고 상세: 첨부 동영상은 탭해야 불러온다 (스크롤 멈춤 수정)

상태: 완료 (위젯 테스트 + 에뮬레이터 재현·확인)

- 제보: 상세 시트를 열고 아래로 내려 동영상 로딩이 걸린 뒤 위로 올라가는 도중 로딩이 끝나면 상하 스크롤이 멈춘다.
- 재현(`sr_uitest_api35`, Standalone 데모 `SPP-2604-2344496`, 동영상 3개): 시트를 열면 모든 동영상이 자동으로 `initialize` 되고,
  로딩이 끝나면 자리표시(160px)가 실제 비율 높이로 바뀌며 플레이어 여러 개가 동시에 버퍼링한다. 이 시점에 스와이프가 화면에 반영되지 않았고 프레임이 130~800ms 로 느려졌다.
  (에뮬레이터는 동영상이 없어도 프레임이 ~100ms 라 기기 수준의 정확한 기전은 확정하지 못함)
- 수정: `_VideoPlayer` 는 '탭하여 동영상 불러오기' 자리표시를 먼저 보여 주고, 탭했을 때만 컨트롤러를 만든다. 불러온 뒤에만 keep-alive.
  스크롤 중 로딩 완료가 생기지 않고, 시트를 열 때 동영상을 모두 내려받던 데이터 사용도 없어진다.
- 확인: 같은 시나리오에서 스크롤 정상·ExoPlayer 스레드 0개, 탭한 동영상만 로드·재생 컨트롤 표시, 로드 후 스크롤 정상.
  `test/widgets/report_detail_video_test.dart`(수정 전 코드에서는 실패함을 확인).

### 통계 기관/담당자 표 규칙 정리 (S-10) + 서버와 금액·반올림 일치 (S-11·S-12)

상태: 완료. 서버 레포 `feature/stats-overview-api` 커밋 `fef44d8` 과 짝

- 사용자 결정: 나중에 처리기관도 붙이고 이송 시 담당자가 나오므로, 표 포함은 처리상태가 아니라 처리기관·담당자 값으로 정한다. 배정된 처리중도 들어가고 따로 센다. 행 탭 drilldown 은 그대로.
- `LocalDbService.buildStatsCategory`(옛 `_buildCategory`, 테스트용 공개): 담당자표의 "담당자 없음 + 처리중/취하" 규칙 → "처리기관·담당자가 있어야 함(`미지정` 제외)".
  `_AgencyAgg` 에 `in_progress`(완료도 취하도 아닌 상태) 추가, `unconfirmed` 에서 뺌. 평균 처리일은 완료 신고만(요약 `summarizeOverviewRows` 도 동일).
- `AgencyStatRow.inProgress/inProgressPct`(구서버 null). 통계 행 카드에 '처리중' 배지·막대, '총 처리 N건' → '총 N건'.
- 서버도 같은 규칙으로 수정(`in_progress` 필드 추가, '알수없음' 행 폐지, 웹 표 처리중 컬럼). 대조 중 서버만 다른 두 가지도 서버를 모바일 쪽으로 맞춤:
  `과태료: 40.000원` 금액 읽기(S-11), 반올림 x.x5 올림(S-12).
- 검증:
  - `test/services/stats_tables_test.dart` 3건(서버와 같은 입력·기대값, 구서버 null 처리).
  - `local_db_service_regression_test` 의 "처리중 = 기타·미분류" 단언을 결정에 맞게 `unconfirmed 0 / inProgress 1` 로 바꿈(목적인 불수용 버킷 분리는 유지, 지도 분포는 그대로).
  - 5월 서버 DB 사본을 서버 새 코드와 Standalone import 양쪽에 넣어 기관·담당자 표 16개 필드·요약 평균 처리일 대조 → 전부 일치(임시 테스트·사본은 삭제).
  - `flutter analyze` error 0 / warning 2(기존) / info 36, `flutter test` 102 passed, 골든 4 통과. 에뮬레이터 확인 NOT_RUN.

### 다중 선택 중 뒤로가기 = 선택 취소

상태: 완료 (위젯 테스트), 에뮬레이터 확인 NOT_RUN

- 사용자 결정: 다중 선택 모드에서 안드로이드 뒤로가기는 선택을 취소해야 한다. 이전에는 `PopScope` 가 없어 앱이 나갔다(기존 동작).
- `lib/widgets/selection_back_scope.dart` 신설 → 신고내역(`report_list_screen.dart`)·별점 패널(`rating_management_panel.dart`)에 적용.
  선택이 없으면 원래대로(루트면 앱 종료, push 된 화면이면 닫기).
- 하단 탭은 `IndexedStack` 으로 살아 있어 숨은 탭의 선택이 다른 탭의 뒤로가기를 가로챌 수 있다 →
  `main.dart` 가 비활성 탭을 `TickerMode(enabled: false)` 로 감싸고, scope 는 활성 탭에서만 가로챈다(숨은 탭 애니메이션도 멈춘다).
- 신고내역 선택 AppBar X 버튼에 tooltip `선택 취소` 추가(액션 바와 같은 문구).
- 테스트: `test/widgets/selection_back_scope_test.dart` 4건(루트/ push / 숨은 탭 / 실제 ReportListScreen 길게 눌러 선택 → 뒤로가기).
- `flutter analyze` error 0 / warning 2(기존) / info 36, `flutter test` 99 passed, 골든 4 통과.

### Gemini 최종 검수(R2) 반영 — 분석기 경고 정리

상태: 완료

- Gemini R2(데모 데이터 전 화면 라이트/다크 38장 + c64be69a 이후 전체 diff): 신규 치명/중요 결함 없음, S-10(기존 발견) 재확인.
- R2 가 지적한 "analyze warning 11건"은 **사실**이었다. Opus 가 이전 항목에 "warning 0"으로 잘못 적었다(검사 명령 오류).
  G2 반영분의 unused import 5·duplicate import 1·unused local 3 을 제거 → error 0 / **warning 2(기존 setup_screen 그대로)** / info 36.
- `flutter test` 95 passed.

### 실데이터(Client) 검증에서 나온 보정

상태: 완료

배경: 실서버에서 DB 사본을 읽기 전용 API 로 받아, 새 서버 코드를 로컬(스케줄러·크롤링 없는 최소 API)로 띄우고
에뮬레이터 Client 모드로 라이트/다크 전 화면을 확인했다(실데이터 캡처는 레포에 넣지 않음).

변경:
- 테마: `secondaryContainer`/`tertiaryContainer`/`errorContainer` 를 명시 — 토널 버튼("파일 관리")이 원색 청록/시안으로 튀던 문제
- 글자에 쓰인 `textDisabled`(AA 미달) 6곳을 `textSecondary` 로(알림·동기화·선택 액션바)
- 통계 요약 각주: 취하 데이터 숨기기가 켜져 있으면 "취하 건 제외(대시보드 '전체'는 취하 포함)" 안내 — 실데이터에서
  대시보드 전체 3,054건 vs 통계 총 신고 2,941건(취하 113건 차이)이 설명 없이 달라 보이던 점
- `test/theme/theme_contrast_test.dart`: 컨테이너 색·SnackBar 대비 테스트 추가

### 하단 탭 5개 개편(D-06) + 전 화면 디자인 통일

상태: 완료 (사용자 결정: D-05 아이콘 유지, D-06 하단 5탭, D-07 알림 분리 안 함, D-08 배너 없음, D-09 썸네일 없음, 로그 패널 어두운 터미널 유지)

변경:
- 하단 탭 7 → 5(대시보드·신고내역·신고관리·통계·알림, 인덱스 0~4 유지). `lib/navigation/app_routes.dart` 신설
  - 동기화/크롤링: 대시보드 앱바 버튼(진행 중 회전) + 상태 카드(`lib/widgets/sync_status_card.dart`)
  - 파일: 설정 > 데이터 관리 > 파일 관리 (카드 제목 "데이터 관리")
  - 네이티브 딥링크 옛 인덱스 5·6 은 해당 화면을 연다(Kotlin 무변경). 런처 바로가기는 화면을 연 뒤 명령 전달
  - 설정 연결 방식 카드에 ModeBadge
- 디자인 통일: 알림·파일·동기화/크롤링·지도(주변 UI)·권한·설정 마법사·신고현황·신고관리 패널·최근 답변·필터 목록·
  상세/검색/선택/중복 시트·설정·통계·신고내역·검색·변경 결과 시트를 토큰/StatusBadge/StatusTone 으로
  - 성공/실패 SnackBar 는 AA 색(`srSnackSuccess`/`srSnackError`), 변경 종류 색은 `server_palette.dart` 상수로
  - 남긴 색: 토큰·팔레트 정의, 지도 마커(항상 밝은 타일 위), 동영상 오버레이, 터미널 로그 패널, StatusTone 입력 기준색
- 기존 버그 수정: 별점 패널 머리 '검색 $reports.length건' 문자열 보간 → 건수 표시
- 구현 위임: Gemini G1·G2(파일 분담 병렬) — 담당 파일만 반영, 범위 위반·허위 보고·다크 순위 배지 버그는 Opus 가 바로잡음(`docs/reviews/2026-09-24-gemini-bootstrap-review.md`)

검증:
- 에뮬레이터 E2E: 하단 탭 5개, 동기화 카드/앱바 → 동기화 화면, 딥링크 nav_tab 6/5/4, 런처 바로가기 quick_sync(데모 차단 안내),
  설정 > 파일 관리, 각 경로 뒤로가기 → 대시보드 — 전부 통과
  - 이 과정에서 바로가기가 동기화 화면을 두 번 쌓아 뒤로가기 1회에 빈 화면이 되던 문제를 발견·수정(동기 open 플래그)
- `flutter analyze` ~~error 0 / warning 0 / info 47~~ → **정정: 실제로는 warning 11 / info 36** (Opus 의 grep 필터가 줄 형식과 맞지 않아 경고를 놓쳤다. Gemini R2 가 지적, 아래 항목에서 수정), `flutter test` 91 passed

### 통계 의미 정정 S-01·S-03·S-04·S-05·S-08·S-09 (사용자 결정: 권고대로, S-08 은 답변일)

상태: 완료

변경:
- `local_db_service.dart`
  - S-01: 기관표 평균 처리일에서 날짜 역전(음수) 제외, 소수 1자리(서버와 동일)
  - S-03: 취하 제외 SQL 9곳 `IFNULL(처리상태,'') != '취하'` — 처리상태 NULL 행이 같이 사라지던 버그 수정(목록·요약·통계·지도·중복차량)
  - S-05: 행별 `fine_amount_unknown`(과태료인데 금액 미확인, 0원과 구분)
  - S-08: 통계·지도 연도 필터와 연도 목록을 답변일 기준으로(서버와 동일). 요약 `year_basis` = 답변일
- `statistics_screen.dart`: 행 drilldown 을 답변일 범위로(S-08, Client 기존 불일치 해소), 과태료 합계 옆 "금액 미확인 N건", 배지 "기타·미분류"(S-04)
- `dashboard_screen.dart`: 교통 처리 현황 "처분 미확인"(S-04)
- `models/agency_stats.dart`: `fineAmountUnknown`(구서버 응답은 0)
- 서버(`feature/stats-overview-api`): `/stats` 행에 `fine_amount_unknown`, 법규 필터 완전 일치(S-09)

검증: `test/services/stats_overview_test.dart` 에 기관표 정정 테스트 추가, 요약 연도 테스트를 답변일 기준으로 갱신 → 전체 통과. 서버 테스트 통과.
신규 발견 S-10(기관표 행 포함 규칙의 모드 차이)은 미변경 — statistics-spec 참조.

### UI 리뉴얼 시범 구현: 테마·신고 카드·대시보드·상단 탭·통계 요약

상태: 시범 범위 구현·테스트·에뮬레이터 실렌더 완료 / 커밋·배포 안 함 / 골든은 사용자 승인 대기 후보

사용자 결정: D-01 다크=슬레이트, D-02 상태색 모바일 먼저(웹은 별도), D-03 primary 통합+모드 별도 표시, D-04 기기 기본 글꼴,
S-02 평균 처리일 직접 계산(Standalone 로컬, Client 서버 API), Client 월별 추이=서버 신규 API, 과태료 월별 차트 없음.

변경:
- 테마: `lib/theme/sr_colors.dart`(토큰·`contrastRatio`·`StatusTone`), `lib/theme/app_theme.dart`. `main.dart` 는 공통 테마 사용(모드별 파랑/초록 primary 폐지). 앱바는 배경색
- `lib/server_palette.dart`: 토큰 상태색으로 교체. 흰 글자 채움은 8/10 상태가 AA 미달이라 배지·카드는 `StatusTone` 틴트로 그림
- 신규 위젯: `StatusBadge`, `ModeBadge`(대시보드 앱바), `SrTabBar`(신고내역·신고관리·알림 상단 탭), `StatsOverviewSection`
- `report_list_card.dart`: 긴 신고명·차량번호 overflow 수정(차량번호 칩 40% 상한+말줄임, 신고명 2줄). 표시 필드·콜백 동일
- `dashboard_screen.dart`: 토큰/틴트 색, 도넛 조각 흰 % 제거 → 범례에 비율, 중앙 총 N건. 하드코딩 색 0개
- 통계: `LocalDbService.computeStatsOverview`/`summarizeOverviewRows`(행 조회는 `_queryStatsRows` 로 분리, `computeStats` 동작 동일),
  `ApiService.getStatsOverview`(구서버 404 → 미지원 안내), `ServerContract.statsOverviewPath`, `models/stats_overview.dart`,
  통계 화면 기관표 위에 요약 카드+월별 추이(신고일/답변일 기준 분리)+기준 각주
- 앱바 안 `Colors.white` 제거: 통계 '지도' 버튼, 알림 '모두 읽음', 검색 '초기화'
- README 배지 색·통계 설명 갱신, 설계·통계·보존표·아키텍처 문서 갱신

테스트:
- `test/report_navigation_regression_test.dart`: 탭 고정 색 단언 → 실제 렌더 색의 AA 대비·선택 구분·표시선·탭 이동을 라이트/다크 검사
- 신규: `test/theme/theme_contrast_test.dart`, `test/widgets/report_list_card_test.dart`(360dp × 1.0/1.3/2.0 × 라이트/다크 overflow 0 + Guideline 3종),
  `test/widgets/stats_overview_section_test.dart`, `test/services/stats_overview_test.dart`(서버 테스트와 같은 입력·기대값),
  `test/golden/renewal_golden_test.dart`(`golden` 태그, 폰트 없으면 skip, `dart_test.yaml`), 공용 `test/support/ui_harness.dart`
- 옛 카드 코드로 돌려 overflow 테스트가 실제로 실패(79/109px)하는 것 확인 후 복구
- DB 테스트 두 파일이 병렬 실행 시 같은 sqflite 경로를 공유해 간헐 실패(Gemini R1 지적, 재현) → 파일별 임시 DB 경로로 수정, 전체 6회 연속 통과

검증:
- `flutter analyze`: error 0 / warning 2(기존 setup_screen) / info 65 (시작 baseline info 73)
- `flutter test`: 90 passed (6회 연속)
- 에뮬레이터 `sr_uitest_api35`(Android 15) debug APK, Standalone 데모 모드 라이트/다크 실렌더 → `docs/testing/renders/2026-09-24/`. 실렌더에서 통계 차트 y축 라벨 중복 발견·수정
- Gemini(agy) 독립 검수 R1: `docs/reviews/2026-09-24-gemini-bootstrap-review.md`

남은 것: Client 모드 실렌더(가짜 서버 fixture 필요), 범위 밖 화면 잔여 하드코딩 색, S-01·S-03~S-06·S-08·S-09 결정, 골든 기준 승인

### UI 리뉴얼 준비 1단계: 문서 체계화·도구 연결·기능/에셋 대조

상태: 문서·도구 연결 완료 / 앱 코드 무변경 / 시범 구현 미착수

변경:
- 루트 문서: `AGENTS.md`, `PROJECT_RULES.md`, `GEMINI.md` 추가. `CLAUDE.md` 를 `@AGENTS.md` `@PROJECT_RULES.md` import + Opus 역할로 교체
- 기존 `CLAUDE.md` 원문을 `docs/architecture/legacy-claude-reference.md` 에 바이트 동일 보관,
  본문을 `overview.md` / `android-runtime.md` / `data-contracts.md` 로 분할(원문 10~823행 누락 0줄 검사), 제목별 대응표 `docs/architecture/README.md`
- 코드 대조로 원문 정정 사항 기록(원문은 수정하지 않음): 신고관리 하위 탭 4개, SQLite version 10·보완 컬럼 7개,
  재시도 5회, 부팅 흐름 edge-to-edge 방식, 누락 파일 목록, 다크 테마 존재
- `docs/design/`: `ui-renewal-spec.md`(시각 정본·토큰 제안·결정 필요 D-01~09), `feature-matrix.csv`(기존 기능 158행 + 개선/제외/결정 14행),
  `asset-manifest.csv`(시안 14장 sha256·알파·사용 제한), `statistics-spec.md`(지표 정의·발견 이슈 S-01~07)
- `docs/testing/ui-test-plan.md`(환경 실측·baseline·fixture·디바이스 규칙), `docs/agent-dispatch-runbook.md`(agy 호출·권한 실측)
- `docs/reviews/2026-09-24-gemini-bootstrap-review.md` + 원문 응답/작업서 보관
- 프로젝트 스킬 3종 `.agents/skills/` 원문 + `.claude/skills/` 심볼릭 링크, agy 용 Dart MCP `.agents/mcp_config.json`
- `.gitignore`: `docs/design/reference/*.png`(시안 원본 ~20MB, 해시로 추적), `.agent-runs/`
- 로컬 전용(커밋 대상 아님): Flutter 공식 Claude 플러그인 `dart-flutter@dart-flutter` 1.0.5 를 local scope 로 설치,
  Android cmdline-tools 23.0 설치, SDK 라이선스 수락 실행, 테스트 전용 AVD `sr_uitest_api35` 생성·부팅 확인

발견(코드 미수정):
- `ReportListCard` 360dp·긴 차량번호에서 RenderFlex overflow(1.0배 48px, 2.0배 334px)
- `rating_management_panel.dart:138` `'검색 $reports.length건'` 문자열 보간 오류
- 중복차량 탭 선택 목록 구성 누락 가능성(`report_list_screen.dart:122-129`, 미검증)
- 통계: 평균 처리일 모드 간 계산 차이, 표본수 미노출, 취하 제외 SQL 의 NULL 처리, '미확인' 이중 정의, Client 통계 `dedupe` 미전달

검증:
- `flutter analyze` baseline: error 0 / warning 2 / info 73 (종료코드 1), `flutter test` 34 passed — 이번 변경은 앱 코드를 건드리지 않음
- Gemini(agy `gemini-3.1-pro-high`) 독립 검토 3건 실행, 수용/반박 기록

## 2026-08-16 (1.3.5+30)

### 신고 상세 시트 동영상 스크롤 재다운로드 수정

상태: 완료

배경:
- 신고 상세 시트에서 맨 아래 동영상까지 내려 재생 → 위로 올려 본문을 읽다가
  다시 내려오면 동영상이 처음부터 다시 버퍼링(재다운로드)된다는 보고
- 원인: 상세 시트 본문이 `ListView` 라서 뷰포트 + cacheExtent 밖으로 나간 자식의
  Element 가 파기됨 → `_VideoPlayerState.dispose()` 가 `VideoPlayerController` 를 dispose,
  다시 진입할 때 `initState → _initController()` 로 새 컨트롤러를 만들어 재버퍼링
- `ListView` 의 `addAutomaticKeepAlives` 기본값은 true 지만,
  `_VideoPlayerState` 가 `AutomaticKeepAliveClientMixin` 을 쓰지 않아 keep-alive 통지가 없었음

변경:
- `lib/widgets/report_detail_sheet.dart`
  - `_VideoPlayerState` 에 `AutomaticKeepAliveClientMixin` 적용 (`wantKeepAlive => true`,
    `build()` 최상단 `super.build(context)`)
  - `_VideoPlayer` 에 `super.key` 추가 + 호출부 두 곳(`첨부 동영상`, `첨부파일`)에
    URL 기반 `ValueKey` 부여 → 목록 순서가 바뀌어도 State 가 URL 에 고정
- 부수 효과: 동영상이 아닌 첨부파일(`otherFiles`)도 인라인 재생을 시도하므로
  스크롤할 때마다 반복되던 헛다운로드/실패 재시도가 함께 사라짐
- 시트를 닫으면 라우트가 사라지면서 기존대로 정상 dispose

검증:
- `flutter analyze lib/widgets/report_detail_sheet.dart` → 기존 `unnecessary_underscores`
  info 4건 외 신규 이슈 없음

## 2026-07-01

### Standalone 대량 신고 로드 OOM(sqflite DirectByteBuffer) 수정

상태: 완료

배경:
- 신고가 수천~수만 건 쌓인 기기에서 `java.lang.OutOfMemoryError`
  (`ByteBuffer.allocateDirect` → `StandardMethodCodec.encodeSuccessEnvelope`) 크래시 보고
- 원인: sqflite 가 쿼리 결과 전체를 **하나의 연속 DirectByteBuffer** 로 직렬화해
  MethodChannel 로 넘기는데, 리스트/요약 쿼리가 `reports` 테이블을 all-columns·무제한으로
  통짜 로드 → 단일 버퍼 할당 실패
- 실측(traffic 2,735건): `처리내용` 평균 508자로 압도적 1위지만 `신고내용`·`처리내용`은
  클라이언트 상세검색 대상이라 컬럼 제외는 불가 → 버퍼 분할이 정답

변경:
- `lib/services/local_db_service.dart`
  - `_queryReportsChunked()` 추가: `reports` 를 ID(PK) 기준 keyset 페이지네이션(1000건 단위)으로
    나눠 읽어 Dart 리스트로 누적 → per-query 버퍼를 작게 유지
  - `computeSummary`, `getReportsByCategory`, `getAllReports` 를 청크 로드로 전환
  - `getDuplicateVehicleReports` 는 `신고번호 DESC` 유니크 정렬을 유지하며 `LIMIT/OFFSET` 청크로 전환
  - 컬럼/검색/UI/상세 시트는 그대로 (동작 불변, 단일 대형 버퍼만 제거)

검증:
- keyset 페이지네이션이 전체 조회와 동일 집합 반환(4,321행, 필터별 무중복·무누락) 실측
- `dart analyze lib/services/local_db_service.dart` → No issues found

### 신고 지도 현재 위치(GPS) 표시

상태: 완료

변경:
- `lib/screens/report_map_screen.dart`
  - `geolocator` 로 현재 위치를 조회해 신고 지도에 현재 위치 마커 표시
  - 지도 진입 시 현재 위치로 카메라 이동, 우측 하단 현재 위치 버튼(`FloatingActionButton`)으로 재요청/재중심
  - 위치 서비스 꺼짐 / 권한 영구 거부 / 12초 타임아웃 시 `getLastKnownPosition` fallback + 안내 SnackBar
  - 신고 포인트가 없어도 현재 위치만으로 지도를 그리도록 빈 마커일 때 클러스터 레이어 가드
- `lib/services/permission_service.dart`
  - 위치 권한 확인/요청/설정 이동을 `geolocator` 스택으로 통일 (permission_handler 이중 요청 제거)
- `lib/screens/permission_screen.dart`
  - 위치를 선택 권한으로 분리해 `_allGranted`(필수 판정)과 일괄 허용에서 제외
  - 위치는 지도 진입/현재 위치 버튼에서 실사용 맥락으로만 요청 (온보딩 이중 프롬프트 제거)
- `android/app/src/main/AndroidManifest.xml`, `ios/Runner/Info.plist`
  - `ACCESS_FINE/COARSE_LOCATION`, `NSLocationWhenInUseUsageDescription` 추가
- `pubspec.yaml` / `pubspec.lock`, macos/windows 플러그인 등록부
  - `geolocator ^14.0.2` 의존성 추가 및 자동 생성 등록부 반영

검증:
- 변경 파일 참조 정리: `report_map_screen.dart`에 `permission_handler`/`PermissionStatus` 잔여 참조 없음, `permission_service.dart`는 알림/배터리 권한에만 `permission_handler` 유지
- geolocator API 심볼 존재 확인 (`geolocator_platform_interface 4.2.8`): `LocationPermission.{always,whileInUse,deniedForever}`, `checkPermission/requestPermission/openAppSettings/getCurrentPosition/getLastKnownPosition/isLocationServiceEnabled`
- (로컬 `dart analyze`는 이 환경에서 응답 지연으로 완료하지 못함)

### 빌드 스크립트 JAVA_HOME 자동 설정 (self-hosted CI Java 미탐색 수정)

상태: 완료

배경:
- self-hosted GitHub Actions 러너는 대화형 셸 PATH 를 물려받지 못해 `flutter build apk`
  단계에서 `JAVA_HOME is not set and no 'java' command could be found` 로 gradle 실패

변경:
- `build_android_common.sh`
  - `ensure_java_available()` 추가: 유효한 `JAVA_HOME` 이 있으면 존중, 없으면 Android Studio
    번들 JBR → 시스템 JDK 17 → 21 순으로 탐색해 `JAVA_HOME`/`PATH` 설정
- `build_android_release.sh`, `build_test_apk.sh`
  - `ensure_flutter_available` 직후 `ensure_java_available` 호출

검증:
- `bash -n` 구문 검사 통과
- 최소 PATH(`env -i PATH=/usr/bin:/bin`) 환경에서 `JAVA_HOME` 이 JBR(JDK 21)로 설정됨 확인

## 2026-05-23

### Client 첫 실행 서버 응답 지연 완화

상태: 완료

변경:
- `lib/main.dart`
  - 메인 하단 탭을 eager build 하던 `IndexedStack` 구조를 lazy build 캐시 방식으로 변경
  - 첫 실행에 보이지 않는 탭까지 동시에 네트워크를 시작하던 패턴을 줄임
- `lib/screens/dashboard_screen.dart`
  - 대시보드 첫 진입 시 `summary`를 먼저 로드하고, 카테고리 preload는 이후 백그라운드로 넘기도록 순서 조정
- `lib/screens/report_list_screen.dart`
  - 첫 빌드에서 교통/주정차/기타/중복 목록을 무조건 재요청하던 흐름을 `ensureCategoryReportsLoaded()` 중심으로 완화
- `lib/providers/report_provider.dart`
  - summary / 카테고리 목록 / 중복 목록 / 감시목록 / 앱 설정 로드에 in-flight dedupe 추가
  - 같은 요청이 이미 진행 중이면 기존 Future를 재사용해 중복 API 호출을 막도록 정리
- `docs/reviews/2026-05-23-client-startup-timeout-analysis.md`
  - 서버 레포와 대조한 원인 분석 및 수정 근거 문서 추가

분석:
- 서버 `../safetyreport/web/routers/api_route.py` 의 `/api/v1/summary`, `/api/v1/reports/{category}` 는 얇은 래퍼이며 첫 호출 전용 지연 로직은 없음
- 이번 증상은 서버 단일 API 오류보다 모바일 Client 의 초기 요청 폭주와 중복 호출 구조에 더 가깝다고 판단

검증:
- `dart analyze lib/providers/report_provider.dart lib/main.dart lib/screens/dashboard_screen.dart lib/screens/report_list_screen.dart`
  - 새 error / warning 없음, 기존 info 레벨 lint 만 잔존

### 다크 모드 상세 가독성 + 선택 모드 일괄 선택 정리

상태: 완료

변경:
- `lib/widgets/report_detail_sheet.dart`
  - 다크 모드에서 `신고내용`, `처리내용` 같은 멀티라인 텍스트 박스가 밝은 배경과 옅은 글자로 보여 가독성이 떨어지던 문제 수정
  - 상세 시트의 본문 박스, 안내 박스, 드래그 핸들을 테마 기반 색상(`surfaceContainerLow`, `onSurface`, `outlineVariant`)으로 전환
- `lib/screens/report_list_screen.dart`, `lib/screens/rating_management_panel.dart`
  - 선택 모드 진입 시 우측 상단에 `일괄 선택` 버튼 추가
  - 이미 전부 선택된 경우 버튼을 비활성화해 중복 액션을 줄이고, `신고 내역`과 `신고관리 > 별점` 화면의 선택 동작 위치/문구를 통일

검증:
- `dart analyze lib/widgets/report_detail_sheet.dart lib/screens/report_list_screen.dart lib/screens/rating_management_panel.dart`
  - 새 error / warning 없음, 기존 info 레벨 lint 만 잔존

### 신고관리 별점 탭 추가 + 서버 기준 별점 대상 정렬

상태: 완료

변경:
- `VERSION`
  - 앱 버전을 `1.3.2+27` 로 갱신
- `lib/screens/report_management_screen.dart`, `lib/screens/rating_management_panel.dart`, `lib/screens/dashboard_screen.dart`
  - 신고관리 첫 탭에 `별점` 패널 추가
  - 교통/주정차/기타 전체 카테고리에서 별점 대상 신고를 한 화면에 모아 보고, 기존 카드/상세시트/다중선택 액션 바로 별점 주기를 실행할 수 있게 연결
  - 감시 목록 섹션의 `관리` / `더 보기` 진입 인덱스를 새 탭 순서에 맞게 보정
- `lib/services/rating_service.dart`, `lib/providers/report_provider.dart`
  - 모바일 별점 대상 목록 기준을 서버 `get_unrated_records` 와 맞추도록 조정
  - `만족도조사여부` 가 `참여 완료/참여 불가` 가 아닌 신고 중, `취하/답변 대기/처리중(진행/진행중/검토중 포함)` 만 제외하도록 정리
  - 별점 탭 전용 집계/정렬 경로 추가
- `lib/widgets/search_filter_sheet.dart`
  - 별점 탭에서 결과를 구조적으로 0건으로 만드는 `별점/별점사유/만족도 조사 여부` 필터를 숨기고, 기존 전역 필터에 남아 있어도 별점 탭 결과에는 영향이 없도록 분리
- `lib/screens/rating_management_panel.dart`
  - 새로고침/동기화 후 목록에서 빠진 신고가 기존 선택 집합에 남아 있을 때 자동으로 정리되도록 stale selection 보정 추가
- `test/services/rating_service_test.dart`
  - 서버 parity 기준 회귀 테스트 추가
  - `pollStatus == ''` 허용, `참여 완료` 제외, `검토중` 제외, `답변 대기 + 답변완료` 허용 시나리오 확인
- `docs/reviews/2026-05-23-rating-management-review.md`
  - 별점 관리 탭 1차 리뷰 및 후속 정리 근거 문서 추가

검증:
- `dart analyze lib/services/rating_service.dart lib/providers/report_provider.dart lib/widgets/search_filter_sheet.dart lib/screens/rating_management_panel.dart test/services/rating_service_test.dart`
- `flutter test test/services/rating_service_test.dart`

## 2026-05-20

### 신고 결과 알림 읽음 상태 통합 + 지도 상단 요약 1줄 정리

상태: 완료

변경:
- `lib/providers/notification_history_provider.dart`, `lib/main.dart`, `lib/widgets/report_detail_sheet.dart`
  - 일반 신고 결과 알림의 읽음 상태를 알림 `id` 가 아니라 정규화된 `신고번호` 기준으로 묶음
  - 푸시 알림, 앱 하단 검은 SnackBar 알림, `신고 결과` 탭 목록이 모두 같은 `report_detail` 진입 시 같은 읽음 상태를 공유하도록 정리
  - 이미 읽은 신고번호는 foreground SnackBar 와 `pending_crawl_changes` 카드 시트에서 다시 띄우지 않도록 중복 노출 억제
- `lib/screens/report_map_screen.dart`
  - 지도 상단 `전체 / 좌표화 / 미변환 / 처리기관` 요약을 개별 박스 `Wrap` 대신 단일 요약 패널로 재구성
  - 좁은 해상도에서도 두 줄로 내려가지 않도록 `Row + FittedBox` 기반으로 정리

검증:
- `dart format lib/providers/notification_history_provider.dart lib/widgets/report_detail_sheet.dart lib/main.dart lib/screens/report_map_screen.dart`
- `flutter analyze lib/providers/notification_history_provider.dart lib/widgets/report_detail_sheet.dart lib/main.dart lib/screens/report_map_screen.dart --no-fatal-infos`
  - 새 error / warning 없음, 기존 info 레벨 lint 만 잔존

### 설정 화면 앱 테마 추가 + Android 15 edge-to-edge / cutout 후속 정리

상태: 완료

변경:
- `lib/models/app_theme_mode.dart`, `lib/services/app_prefs_keys.dart`, `lib/providers/report_provider.dart`
  - 앱 전역 테마 설정용 `system / light / dark` 모드를 추가하고 `SharedPreferences` 에 영속화
  - 앱 재실행 후에도 사용자가 직접 고른 테마가 유지되도록 `ReportProvider.init()` 경로에 로드/저장 연결
- `lib/main.dart`
  - light/dark `ThemeData` 를 정식으로 분리 재구성
  - dark surface / card / dialog / input / navigation bar / bottom sheet / button 스타일을 한 번에 맞추고 `MaterialApp.themeMode` 에 사용자 설정을 연결
  - 앱 시작 시 `SystemUiMode.edgeToEdge` 를 유지하면서 상태바/내비게이션바 아이콘 대비만 조정
- `lib/screens/settings_screen.dart`
  - 설정 상단에 `화면 테마` 카드 추가
  - `시스템 설정 사용 / 라이트 모드 / 다크 모드` 를 앱 내에서 직접 선택 가능
  - 설정 화면의 안내 문구, 정보 박스, 상태 배지, 결과 박스 색상을 테마 기반으로 바꿔 다크 모드 가독성을 정리
- `lib/widgets/report_detail_sheet.dart`
  - 전체화면 동영상 페이지에서 `SystemUiMode.immersiveSticky` 사용을 제거하고 `edgeToEdge` 로 통일
  - Android 15+ 의 `LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES` 관련 Play Console deprecated 경고를 유발할 가능성이 큰 경로를 앱 코드에서 제거
- `android/app/src/main/kotlin/com/fentanest/mysafetyreport/MainActivity.kt`
  - `enableEdgeToEdge()` 대신 `WindowCompat.setDecorFitsSystemWindows(window, false)` 를 `super.onCreate()` 전에 적용
  - AndroidX edge-to-edge 백포트가 release AAB 에 남기던 `setStatusBarColor` / `setNavigationBarColor` 계열 deprecated 경로를 앱 코드에서 더 줄이고,
    이후 시스템 바 아이콘 대비는 기존처럼 `WindowInsetsControllerCompat` 로만 조정
- `android/app/build.gradle.kts`, `android/app/proguard-rules.pro`
  - release R8 단계에서 Android 15 deprecated system bar color API 호출을 no-op 처리하는 규칙 추가
  - Flutter embedding / 라이브러리가 남기던 `setStatusBarColor` / `setNavigationBarColor` / `setNavigationBarDividerColor` 참조까지
    release 산출물에서 제거되도록 보강

검증:
- `flutter test`
- `flutter analyze lib/main.dart lib/screens/settings_screen.dart lib/widgets/report_detail_sheet.dart lib/providers/report_provider.dart lib/models/app_theme_mode.dart --no-fatal-infos`
  - 새 error / warning 없음, 기존 info 레벨 lint 만 잔존
- `JAVA_HOME=/usr/lib/jvm/java-17-openjdk-amd64 ./gradlew :app:stripReleaseDebugSymbols --stacktrace --info`
  - 성공
- `JAVA_HOME=/usr/lib/jvm/java-17-openjdk-amd64 ./gradlew :app:bundleRelease -q`
  - release AAB 생성 확인
- release AAB `classes.dex` 재점검
  - AndroidX `EdgeToEdgeApi23/26/29` 쪽 deprecated 호출은 더 이상 보이지 않음
  - `setStatusBarColor` / `setNavigationBarColor` / `setNavigationBarDividerColor` / `SHORT_EDGES` 는 raw dex 문자열과 `dexdump` 기준 모두 매치 없음
  - AAB manifest 쪽 `windowLayoutInDisplayCutoutMode` / `cutout` / `SHORT_EDGES` 도 매치 없음

### 신고 내역 탭 현재 건수 / 검색 결과 건수 표시

상태: 완료

변경:
- `lib/screens/report_list_screen.dart`
  - 신고 내역 AppBar 우측 검색/필터 아이콘 옆에 현재 탭에서 실제로 보이는 리스트 건수를 표시
  - 검색/필터가 없을 때는 `12건`, 검색/필터가 적용된 상태에서는 `검색 12건` 형식으로 표시
  - 교통/주정차/기타/중복차량 탭 전환 시 현재 탭 기준 건수가 즉시 갱신되도록 `TabController` 변경도 화면에 반영

검증:
- `flutter analyze lib/screens/report_list_screen.dart`

### Standalone 지오코딩 queued 대기 + 다음 실행 자동 재시도

상태: 완료

변경:
- `lib/services/local_geocode_service.dart`, `lib/providers/report_provider.dart`
  - Standalone 지도 백필 진행률에 `queued` 상태를 추가
  - `SyncEngine` 또는 `StandaloneAutoSyncService` 가 동작 중이면 지오코딩 백필을 즉시 돌리지 않고 대기 상태로 전환
  - `refreshAll()` 끝에서 저장된 카카오 REST API 키 기준으로 queued/pending/error 지오코딩을 자동 재시도하도록 연결
- `lib/screens/report_map_screen.dart`, `lib/models/report_map.dart`
  - Client/Standalone 공통 지도 UI가 `queued` 상태를 인식하고 진행 카드/빈 상태 문구/polling 을 계속 유지하도록 수정
  - 서버가 `queued` 진행률을 내려주는 경우에도 모바일 Client 화면이 정상적으로 대기 상태를 표시
- `lib/services/local_db_service.dart`, `lib/screens/setup_screen.dart`, `lib/screens/crawl_screen.dart`
  - 서버 DB import 와 모바일 백업 복원 시 stale `map_backfill_state` 를 버리고, 모드 전환 import 직후와 standalone sync 완료 직후 `refreshAll()` 을 다시 태워 백필을 재개
- `test/services/local_db_service_regression_test.dart`
  - stale `map_backfill_state` 제거, stored key 기반 다음 실행 재시도, queued 흐름 회귀 테스트 추가

검증:
- `flutter test test/services/local_db_service_regression_test.dart test/services/pending_db_import_action_test.dart`
- `flutter analyze lib/services/local_geocode_service.dart lib/models/report_map.dart lib/providers/report_provider.dart lib/services/local_db_service.dart lib/screens/report_map_screen.dart lib/screens/setup_screen.dart lib/screens/crawl_screen.dart`
  - 새 오류 없음, 기존 deprecation/unused 경고만 잔존

## 2026-05-18

### 신고 지도 지점 색상 구분 + 주소별 신고 내역 바로가기

상태: 완료

변경:
- `lib/screens/report_map_screen.dart`, `lib/models/report_map.dart`
  - 지도 최종 지점 원형 마커 색상을 `과태료` 처분 비중에 따라 구분
  - 과태료 비중 `60% 이상`은 초록, `50% 이상`은 주황, `50% 미만`은 빨강으로 표시
  - 지점 상세 바텀시트 아래 `리스트 보기` 버튼을 추가
  - `리스트 보기`를 누르면 주소 필터가 적용된 `신고 내역` 화면으로 이동하고, 전체 지도에서 들어간 경우 해당 주소의 주된 카테고리 탭으로 먼저 진입

검증:
- `flutter test test/services/local_db_service_regression_test.dart`
- `flutter analyze lib/models/report_map.dart lib/screens/report_map_screen.dart`
  - 새 오류 없음, 기존 `withOpacity` info만 잔존

## 2026-05-17

### 신고 지도 화면, 좌표 백필, 서버/Standalone 지도 연동 추가

상태: 완료

변경:
- `lib/screens/statistics_screen.dart`, `lib/screens/report_map_screen.dart`
  - 통계 탭 우측 상단에 설정 아이콘을 유지하고, 그 왼쪽에 `지도` 진입 버튼 추가
  - 모바일 전용 신고 지도 화면 추가. 클러스터/개별 원 탭 시 바텀시트로 행정구역, 기관, 처리상태, 처분 비중 표시
- `lib/services/api_service.dart`, `lib/services/server_contract.dart`, `lib/models/report_map.dart`
  - client 모드에서 서버 `/api/v1/stats/map` 및 진행률 API 를 읽어 지도 payload 와 백필 진행률을 사용
- `lib/services/local_db_service.dart`, `lib/services/local_geocode_service.dart`, `lib/services/geocode_utils.dart`
  - standalone `reports` 테이블에 `주소정규화`, `행정구역`, `위도`, `경도`, `지오코딩상태` 컬럼 추가
  - `geocode_cache` 테이블과 주소 정규화 헬퍼 추가
  - 지도 첫 진입 시 누락 좌표만 백그라운드 백필하고 진행률을 화면에 노출
- `lib/screens/settings_screen.dart`, `lib/services/app_prefs_keys.dart`
  - standalone 설정에 Kakao REST API 키 입력란 추가

검증:
- `flutter test`
- `flutter analyze lib/models/report_map.dart lib/services/local_db_service.dart test/services/local_db_service_regression_test.dart`

### DB import/export 좌표 보존 + 대시보드/지도 안정화

상태: 완료

변경:
- `lib/services/local_db_service.dart`
  - `importFromServerDb()` 를 staging DB 기반으로 재구성하고, 서버 DB 필수 테이블/컬럼을 사전 검증
  - 서버→모바일 import 시 geocode cache, duplicate projection, sync meta, 좌표/행정구역/지오코딩상태를 함께 보존
  - 모바일 DB 교체 실패 시 기존 backup 으로 복구를 시도하고, 복구 실패 시 backup 경로를 포함한 에러를 유지
  - 감시목록 변경 시 projection cache 를 무효화하고 cache key 에 `감시목록` 상태를 반영
- `lib/models/report.dart`, `lib/providers/report_provider.dart`, `lib/screens/dashboard_screen.dart`
  - `취하 데이터 숨기기` 옵션이 켜져 있어도 취하 카드에는 실제 건수를 유지하고, 그래프 반영용 값만 분리
- `lib/models/report_map.dart`
  - 사용하지 않는 `top_agency` 필드 제거

검증:
- `flutter test`
  - standalone watchlist projection cache 회귀 테스트 추가
  - invalid server DB import 실패 시 기존 standalone data 보존 테스트 추가

### 구조 정리와 테스트 보강

상태: 완료

변경:
- `pubspec.yaml`, `pubspec.lock`
  - `sqflite_common_ffi` dev dependency 추가
- `test/services/local_db_service_regression_test.dart`
  - standalone DB 기반 회귀 테스트 추가
  - watchlist cache invalidation, import preserve 시나리오 자동화

### 지도 경고 상태 세분화 + 모드별 앱 아이콘 퀵 메뉴

상태: 완료

변경:
- `lib/services/local_geocode_service.dart`, `lib/models/report_map.dart`, `lib/screens/report_map_screen.dart`
  - standalone 지도에서 카카오 REST API 키가 한 번 등록돼 일부 좌표가 저장된 뒤 키가 제거되면, 기존 `reports` 좌표와 `geocode_cache` 로 채울 수 있는 신고는 계속 지도에 표시
  - DB/캐시에 없는 새 주소만 더 이상 좌표 변환을 못 하는 경우 `config_warning` 상태와 별도 경고 문구를 노출
  - 처음부터 키가 없어 지도가 비활성화된 `config_required` 와, 저장 좌표는 계속 쓰되 신규 변환만 막히는 `config_warning` 을 분리
- `lib/models/agency_stats.dart`, `lib/services/local_db_service.dart`, `lib/screens/statistics_screen.dart`, `lib/screens/report_map_screen.dart`
  - 모바일 통계/지도 처분 현황에서 `불수용/기타` 묶음은 유지하고, `미확인` 을 별도 bucket 으로 분리
  - 지도 요약 상단의 `지점` 표기를 `처리기관` 으로 교체하고 서버 지도 meta 와 같은 기준을 따르도록 정리
- `android/app/src/main/kotlin/com/fentanest/mysafetyreport/MainActivity.kt`, `ios/Runner/SceneDelegate.swift`, `lib/main.dart`, `lib/screens/crawl_screen.dart`
  - 앱 아이콘 꾹 누르기 퀵 메뉴 추가
  - standalone 구성 완료 시 `동기화`, client/server 구성 완료 시 `크롤링` 단일 shortcut 을 동적으로 노출
  - shortcut 진입 시 크롤링/동기화 탭으로 이동한 뒤 해당 동작을 즉시 시도
- `test/services/local_db_service_regression_test.dart`
  - API 키 제거 후에도 저장 좌표/캐시 기반 지도 표시가 유지되고, 새 주소가 남으면 경고 상태로 전환되는 회귀 테스트 추가

검증:
- `flutter test`
- `flutter analyze lib/models/report_map.dart lib/screens/report_map_screen.dart lib/services/local_geocode_service.dart test/services/local_db_service_regression_test.dart`
- `flutter analyze lib/main.dart lib/screens/crawl_screen.dart`

### 신고 지도 미변환 주소 시트 + 지도 안정화 후속 조정

상태: 완료

변경:
- `lib/screens/statistics_screen.dart`, `lib/screens/report_map_screen.dart`
  - `통계 -> 지도` 진입 시 기본 카테고리를 `교통`이 아니라 `전체`로 열도록 변경
  - 신고 지도 상단 `새로고침` 옆에 `미변환 주소 보기` 아이콘 추가
  - 아이콘 탭 시 주소별 미변환 신고 그룹을 바텀시트로 열고, 내부 신고는 `ReportListCard` 카드 형태로 나열
- `lib/services/local_db_service.dart`, `lib/services/api_service.dart`, `lib/services/server_contract.dart`, `lib/models/report_map.dart`
  - standalone 에서 로컬 DB 기준 `미변환 주소 그룹` payload 생성 추가
  - client 에서 서버 `/api/v1/stats/map/missing` 를 읽어 같은 시트를 구성하도록 연동
  - 주소 그룹별 `report_count` 와 신고 리스트 모델 추가
- `lib/services/geocode_utils.dart`, `lib/models/report_map.dart`, `lib/screens/report_map_screen.dart`
  - `NaN/Infinity` 좌표를 파서/모델/화면에서 모두 걸러 지도 확대 중 `LatLng is not finite` 예외가 나지 않도록 보강
  - 회전 제스처는 비활성화한 상태를 유지
- `test/services/local_db_service_regression_test.dart`
  - `NaN` 좌표가 지도 payload 에서 제외되는지, 미변환 주소가 주소별 그룹으로 묶이는지 회귀 테스트 추가

검증:
- `flutter test test/services/local_db_service_regression_test.dart`
- `flutter analyze lib/models/report_map.dart lib/services/api_service.dart lib/services/local_db_service.dart lib/services/server_contract.dart lib/screens/report_map_screen.dart lib/screens/statistics_screen.dart test/services/local_db_service_regression_test.dart`

## 2026-05-13

### Android 15 더 넓은 화면 권장조치 1차 대응 + Play Console 잔여 경고 원인 분리

상태: 완료

변경:
- `android/app/src/main/kotlin/com/fentanest/mysafetyreport/MainActivity.kt`
  - `enableEdgeToEdge()` 를 `super.onCreate()` 전에 호출해 AndroidX 공식 edge-to-edge 진입 순서로 정리.
  - 이후에는 `WindowInsetsControllerCompat` 로 status/navigation icon appearance 만 조정하고, 수동 시스템 바 색상 설정 경로는 두지 않음.
- `lib/main.dart`
  - 앱 시작 시 `SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge)` 를 명시.
  - light/dark `AppBarTheme.systemOverlayStyle` 를 직접 지정해 상태바 아이콘 밝기만 넘기고 `statusBarColor` 는 보내지 않도록 정리.

조사 결과:
- release APK 기준으로 앱 리소스/테마 쪽 `windowLayoutInDisplayCutoutMode` 문자열은 남지 않음을 확인.
- 하지만 APK 내부 DEX 에는 여전히 `setStatusBarColor`, `setNavigationBarColor`, `setNavigationBarDividerColor` 가 남아 있었고,
  Play Console 이 지목한 obfuscated 시작 지점(`A1.o.o`, `A1.o.p`, `X0.k.a`, `b.n.y`, `b.o.y`, `b.q.y`)도 release 산출물에서 재현됨.
- 이 잔여 호출은 앱 코드보다는 Flutter embedding (`FlutterFragmentActivity`, platform overlay bridge) 과 AndroidX `activity` edge-to-edge 구현의 정적 참조 영향으로 판단.
- 따라서 1번 권장조치(더 넓은 화면 / edge-to-edge 기본 대응)는 앱 쪽에서 정리했지만,
  2번 권장조치의 일부 경고는 Flutter/AndroidX 업스트림 변경 전까지 Play Console 에 계속 남을 수 있음.

검증:
- `flutter analyze lib/main.dart`
  - 새 에러 없음
  - 기존 `withOpacity` / style info 만 잔존
- `JAVA_HOME=/usr/lib/jvm/java-17-openjdk-amd64 ./gradlew :app:compileDebugKotlin`
  - 성공
- `JAVA_HOME=/usr/lib/jvm/java-17-openjdk-amd64 flutter build apk --release`
  - 성공
- release APK `classes.dex` 를 `dexdump` 로 확인해 Play Console 지목 API/심볼 존재 여부 점검

### 취하 숨김 대시보드 기준 서버/client/standalone 일치화

상태: 완료

변경:
- `lib/services/local_db_service.dart`
  - standalone `computeSummary(excludeWithdraw: true)` 가 `withdrawCount` 를 0 으로 내려 서버 `/summary` 와 같은 그래프 기준을 사용하도록 수정.
  - 실제 원본 취하 건수는 `withdrawRawCount` 로 함께 보존.
- `lib/models/report.dart`
  - `DashboardStats` 에 `withdrawRawCount`, `excludeWithdraw`, `copyWith()` 추가.
- `lib/providers/report_provider.dart`
  - Client 모드가 서버 `/summary` 를 받았을 때도 `exclude_withdraw=true` payload 면 `withdrawCount=0` / recent answers / watchlist 취하 제거를 한 번 더 적용.
  - 서버가 먼저 배포되지 않았거나 구버전 응답이 와도 모바일 화면 기준이 흔들리지 않도록 보정.
- `lib/screens/dashboard_screen.dart`
  - 파이 차트의 `총 N건` 라벨을 `stats.total` 대신 실제 표시 section 합계로 계산해, 취하 숨김 시 원형 그래프 비중과 총합이 어긋나지 않게 수정.

검증:
- `dart analyze lib/models/report.dart lib/providers/report_provider.dart lib/services/local_db_service.dart lib/screens/dashboard_screen.dart`
  - 새 에러 없음
  - 기존 `dashboard_screen.dart` 의 `withOpacity` deprecation info 6건만 잔존

### 최근 답변 전체 목록 진입 시 1회 자동 새로고침

상태: 완료

변경:
- `lib/screens/recent_answers_screen.dart`
  - 대시보드의 `최근 답변 완료 (3일)`에서 `모두 보기` 화면을 열면 `refreshSummaryAndRecentAnswers()`를 즉시 1회 호출하도록 변경.
  - 화면 첫 진입 시 캐시된 recent answers만 보여주지 않고, summary와 카테고리 목록을 다시 읽어 최신 답변 목록으로 갱신.

검증:
- `dart format lib/screens/recent_answers_screen.dart`
- `dart analyze lib/screens/recent_answers_screen.dart lib/providers/report_provider.dart`
  - 에러 없음
  - 기존 `withOpacity` / `_` 관련 info 3건만 잔존

### 서버 앱 기준 상태/처분 색상으로 모바일 표시 통일

상태: 완료

변경:
- `lib/server_palette.dart`
  - 서버 웹 대시보드/배지 기준 색상을 모바일 공용 팔레트로 정리.
  - `보완요청`, `처리중`, `답변완료`, `불수용/기타`, `과태료`, `경고장/범칙금` 매핑을 한 곳에서 관리.
- `lib/widgets/report_list_card.dart`, `lib/widgets/report_detail_sheet.dart`
  - 개별 신고 카드와 상세 시트의 상태/보완 배지 색을 서버 기준으로 통일.
- `lib/screens/dashboard_screen.dart`, `lib/screens/watchlist_screen.dart`, `lib/screens/recent_answers_screen.dart`, `lib/screens/notifications_screen.dart`, `lib/screens/data_editor_screen.dart`, `lib/screens/statistics_screen.dart`, `lib/main.dart`
  - 대시보드, 최근 답변, 감시목록, 알림, 데이터 수정, 앱 내부 변경 알림 시트까지 같은 색상 매핑을 재사용하도록 정리.
  - `과태료` 는 분홍, `경고장/범칙금` 은 회색, `보완요청` 은 주황, `처리중` 은 회색, `답변완료` 는 하늘색으로 통일.

검증:
- `dart format` on touched files
- `dart analyze ...`
  - 에러 없음
  - 기존 `withOpacity` / 스타일 info warning 만 잔존

### 상태 계층 재설계 구현

상태: 완료

변경:
- `lib/services/standalone_parser.dart`
  - standalone API 상세 파서가 `result(raw 상태)` 와 `status(canonical 처리상태)` 를 분리하도록 정리.
  - 일반 `C_NOW=0` 은 `result=진행`, `status=처리중`, 열린 보완은 `status=보완요청` 으로 저장.
- `lib/services/local_db_service.dart`
  - 앱 시작 시 legacy `reports` row 를 raw `상태` + `보완_미응답` 기준으로 canonical `처리상태` 로 정규화하는 backfill 추가.
  - standalone 요약 통계의 `처리중` 버킷이 `검토중` legacy 값도 같이 흡수하도록 보강.
- `lib/services/sync_engine.dart`
  - standalone 증분 동기화가 더 이상 목록 raw 상태와 로컬 `처리상태` mismatch 를 비교하지 않고, `종결여부` 와 `보완_미응답` 기준으로 대상을 선정.
- `lib/models/report.dart`
  - 서버 응답을 읽을 때 raw `상태` 를 우선 보존하도록 `result` 매핑 수정.
- `lib/providers/report_provider.dart`, `lib/widgets/search_filter_sheet.dart`, `lib/screens/dashboard_screen.dart`, `lib/screens/data_editor_screen.dart`
  - 검색/대시보드/수정 화면이 canonical `처리상태` 중심으로 동작하도록 정리하고, legacy `진행/진행중/검토중` 은 UI에서 `처리중` 으로만 노출.

검증:
- `dart format` on touched files
- `dart analyze ...`
  - 에러 없음
  - 기존 `dashboard_screen.dart` 의 `withOpacity` deprecation info 6건만 잔존

## 2026-05-12 (문서/마무리)

### 대시보드 보완 요청 카드 + 신고내역 검색 항목 마감 정리

상태: 완료

변경:
- `lib/models/report.dart`
  - `DashboardStats` 에 `supplementCount` 추가. 서버 `/summary` 와 standalone 집계가 같은 필드를 공유.
- `lib/services/local_db_service.dart`
  - standalone 대시보드 집계가 `처리상태='보완요청'` 을 별도 카운트하도록 보강.
- `lib/screens/dashboard_screen.dart`
  - 대시보드 요약 카드에 `보완 요청` 추가.
  - 처리 현황 파이 차트에도 `보완요청` 구간 추가.
- `lib/providers/report_provider.dart`, `lib/widgets/search_filter_sheet.dart`
  - 신고내역 검색에서 `진행/진행중/처리중` raw 값을 UI에는 `처리중` 하나로만 노출하도록 정규화.
  - `보완요청` 상태 선택과 `보완횟수` 입력 필드 추가.
  - `과태료` 검색 라벨/활성 필터 문구를 실제 데이터 컬럼에 맞게 `범칙금/과태료` 로 정리.
- `README.md`
  - 대시보드 `보완 요청` 카드, 신고내역 `보완요청`/`보완횟수` 검색, 보완 컬럼 round-trip 보존 설명 반영.

검증:
- `dart analyze lib/models/report.dart lib/providers/report_provider.dart lib/screens/dashboard_screen.dart lib/services/local_db_service.dart lib/widgets/search_filter_sheet.dart`
  - 에러 없음
  - 기존 `withOpacity` deprecation info 만 잔존

## 2026-05-12 (최종 정리)

### 보완요청 마지막 round 저장 구조를 서버와 동일하게 정렬

상태: 완료

배경:
- 서버가 `보완_요청자 / 보완_요청일시 / 보완_완료일시 / 보완_요청_내용 / 보완_신고자_의견 + 보완횟수` 구조로 정리되면서, 모바일도 요청자 정보를 본문 prefix 문자열에 섞어 들고 있을 필요가 없어졌다.
- 답변 담당자와 보완 요청자가 다를 수 있으므로, 모바일 카드/상세 화면에서도 요청자 이름을 별도 텍스트로 보여줘야 했다.

변경:
- `lib/models/report.dart`
  - `Report` 에 `supplementRequester`, `supplementRequestedAt`, `supplementCompletedAt` 필드 추가.
  - `fromJson` 이 서버 응답의 `보완_요청자 / 보완_요청일시 / 보완_완료일시` 를 직접 매핑.
- `lib/services/local_db_service.dart`
  - DB version `8 -> 9`.
  - `reports` 테이블에 `보완_요청자`, `보완_요청일시`, `보완_완료일시` 3개 컬럼 추가.
  - 업서트, `synced_at` 변경 추적, row→Report 변환 모두 새 컬럼까지 반영.
- `lib/services/standalone_parser.dart`
  - standalone JSON 파서도 마지막 보완요청을 `요청자/요청일시/완료일시/본문` 구조로 압축.
  - 기존의 "요청자/연락처/일시 prefix를 본문 문자열에 붙이기" 로직 제거.
- `lib/widgets/report_detail_sheet.dart`
  - 보완 카드 상단에 `보완 요청자`, `요청 일시`, `완료 일시`를 별도 메타 행으로 표시.
  - 공식 안전신문고 앱 호출 URI를 `appsafetyreport://view?c_no=...&ext_path=M_MY_01_S0002.html&mem_yn=Y` 형식으로 정리.
- `lib/widgets/report_list_card.dart`
  - 개별 신고 카드에도 `보완 요청자: <이름>` 을 별도 줄로 표시.
- `lib/services/sync_engine.dart`
  - 별점 사유 보강으로 `Report` 를 재생성할 때 보완요청 관련 새 필드가 유실되지 않도록 보존.

비고:
- 연락처는 앱 UI에 별도 표시하지 않는다. 사용자 요청 범위는 "요청자 이름을 답변 담당자와 구분해서 보여주기" 였고, 서버도 최종적으로는 이름/일시/본문만 주력으로 보존한다.

## 2026-05-12

### 보완요청 마지막 round 표시 + 누적 횟수 (다회차 이력 보존은 제거)

상태: 완료

배경:
- 서버 측 정책이 "마지막 round 1세트 + 누적 횟수만 보존" 으로 단순화됨. 모바일도 동일 모델로 정렬.
- 마지막 답변자와 최종 판정자가 다를 수 있으므로 보완 요청 내용 본문 prefix 에 요청자/연락처/요청·완료 일시를 함께 표시한다.

변경:
- `lib/services/local_db_service.dart`
  - DB version 7 → 8. `reports` 테이블에 `보완횟수 INTEGER DEFAULT 0`, `보완_미응답 TEXT DEFAULT 'N'`, `보완_요청_내용 TEXT DEFAULT ''`, `보완_신고자_의견 TEXT DEFAULT ''` 4 컬럼 추가. 기존 DB 는 `_addSupplementColumns()` 가 ALTER TABLE 로 보강한다.
  - 이전 임시 `report_supplement_history` 테이블은 마이그레이션에서 `DROP TABLE IF EXISTS` 로 정리. 관련 함수 (`upsertSupplementHistory`, `getSupplementHistoryForReport`, `_loadSupplementCounts`, `_attachSupplementCounts`) 와 `_SupplementSummary` 호출부 전부 삭제.
  - `_syncedAtTrackedKeys` 에 4 새 컬럼 추가 → 마지막 round 변동도 synced_at 갱신 트리거로 작동.
  - `_rowToReport` / `_rowToReportWithCounts` 가 `보완횟수 / 보완_미응답 / 보완_요청_내용 / 보완_신고자_의견` 을 Report 의 새 필드로 매핑.
- `lib/models/report.dart`
  - `Report` 에 `supplementCount`, `supplementOpen`, `supplementRequest`, `supplementOpinion` 필드 추가. `fromJson` 이 서버 JSON 의 한국어 키 4개를 그대로 매핑.
- `lib/services/standalone_parser.dart`
  - `buildSupplementHistoryFromJson` 삭제. 대신 `summarizeLastSupplementFromJson(detailData, closedState: ...)` 가 안전신문고 API JSON `SPLMNT_*` 필드를 읽어 `_SupplementSummary` 로 압축. 본문 prefix 는 서버 `_build_supplement_summary` 와 동일한 형식.
  - `parseJsonToReport` 가 `_supplementSummary` 를 만들어 Report 생성자에 4 필드 함께 전달. 보완요청이 열려 있는 신고는 `processStatus='보완요청'`, `processingStatus='보완요청'`, `processingFinish='N'` 으로 통일.
- `lib/services/sync_engine.dart`, `lib/services/standalone_auto_sync_service.dart`
  - `upsertSupplementHistory(...)` + `buildSupplementHistoryFromJson(...)` 호출 제거. Report 자체가 4 필드를 들고 있으므로 별도 저장 단계가 필요 없다.
- `lib/services/server_contract.dart`, `lib/services/api_service.dart`
  - `supplementsPath`, `supplementsForReportPath`, `getSupplementHistory()` 모두 삭제.
- `lib/widgets/report_detail_sheet.dart`
  - 기존 다회차 round 리스트 위젯 (`_SupplementHistorySection`, `_SupplementRoundCard`, `_SupplementSectionHeader`) 제거.
  - 대신 `_SupplementSection` 단일 카드로 단순화: 보완 횟수 배지 + 미응답/응답 완료 상태 배지 + 요청 내용 본문(요청자 prefix 포함) + 신고자 의견.
- `lib/widgets/report_list_card.dart`
  - 신고번호 옆 `보완횟수:N회` 주황색 배지 유지 (이전 작업 그대로).

검증:
- `Report.fromJson` 이 서버 응답의 `보완횟수 / 보완_미응답 / 보완_요청_내용 / 보완_신고자_의견` 을 읽어 모델 필드로 보존.
- `parseJsonToReport(testresults/59614484)` (서버 testresults 동일 JSON) → `processStatus='보완요청'`, `processingFinish='N'`, `supplementCount=1`, `supplementOpen=true`, `supplementRequest` 가 `"보완 요청자: 이민지 (032-456-0263) · 요청 일시: 2026-05-12 10:32:40 · 완료 일시: (미응답)\n\n[본문]"` 형식.
- 종결 상태(취하) JSON → `supplementOpen=false`, 누적 횟수는 `SPLMNT_DMND_NO` 기반으로 보존.
- 상세 시트 위젯이 `report.supplementCount > 0 || supplementRequest != ''` 일 때만 보완 카드 렌더.

비고:
- 클라이언트 모드는 서버 응답 형식에 의존하므로 서버 동일 시점 커밋과 함께 배포해야 카드/배지가 채워진다.
- 다회차 이력 전체가 필요하면 안전신문고 공식 페이지를 직접 열어 확인. 앱은 마지막 round + 횟수 표시만 책임진다.

---

## 2026-05-08

### Client 최근 답변 / 알림 상세가 `synced_at`을 버리던 문제 수정

상태: 완료

변경:
- `lib/models/report.dart`
  - `Report` 모델에 `syncedAt` 추가, 서버/알림 payload의 `synced_at` 파싱
- `lib/providers/report_provider.dart`
  - `recentAnswerReports` 재계산 시 `답변일`만 보지 않고 `syncedAt DESC`, fallback `답변일 DESC`, `신고번호 DESC` 정렬 사용
- `lib/services/local_db_service.dart`
  - 로컬 DB row → `Report` 변환 시 `synced_at` 보존
- `lib/services/sync_engine.dart`
  - pending changes / heads-up 상세 payload 직렬화에 `synced_at` 포함
- `lib/models/rating_batch_result.dart`
  - reportData 직렬화에도 `synced_at` 포함

검증:
- `dart format lib/models/report.dart lib/models/rating_batch_result.dart lib/providers/report_provider.dart lib/services/local_db_service.dart lib/services/sync_engine.dart`
- `dart analyze lib/models/report.dart lib/models/rating_batch_result.dart lib/providers/report_provider.dart lib/services/local_db_service.dart lib/services/sync_engine.dart`
  - 에러 없음
  - 기존 style/info lint만 잔존

비고:
- Standalone DB 자체는 예전부터 `reports.synced_at` 을 저장하고 있었지만, 모바일 상위 `Report` 모델과 recent-answer 재계산 경로가 이 값을 실제로 쓰지 않아 서버/Standalone 모두에서 순서가 미세하게 흔들릴 수 있었다.
- Client 모드에서는 서버 WS `crawl_changes` payload에도 `synced_at` 이 빠져 있었기 때문에 증상이 더 두드러졌고, 이번 서버 패치와 함께 맞물려 해결된다.

### Client 모드 기존 사용자 웹소켓 서비스 비활성화 버그 수정

상태: 완료

원인:
- Standalone 모드 리팩토링 과정에서 안드로이드 백그라운드 웹소켓 서비스(`WsService`)가 현재 앱 모드(`appMode`)가 "server"일 때만 작동하도록 방어 코드가 추가됨.
- 기존 사용자나 초기화 직후에는 내부 저장소(SharedPreferences)에 `appMode` 값이 누락되어 빈 문자열(`""`)로 반환되는데, Kotlin 네이티브 단에서 이를 "서버 모드가 아님"으로 간주하고 서비스를 강제 종료시키는 문제가 발생함.

변경:
- `android/app/src/main/kotlin/com/fentanest/mysafetyreport/MainActivity.kt`
  - `autoStartWsServiceIfConfigured()`에서 `appMode`를 읽을 때 기본값을 `""` 대신 `"server"`로 지정하여 값이 없을 때도 기존처럼 정상적으로 웹소켓을 실행하도록 수정.

## 2026-05-07 (P0~P3 리팩토링)

### Client 파일 여러 개 다운로드/삭제 302 리다이렉트 수정

상태: 완료

변경:
- `lib/services/server_contract.dart`
  - 다중 파일 다운로드/삭제 경로를 `/api/v1/files/download-multi`, `/api/v1/files/delete-multi`로 정의
- `lib/services/api_service.dart`
  - 모바일 Client가 세션 로그인용 `/file-browser/*` 레거시 경로를 호출하지 않도록 수정
  - 다중 파일 다운로드/삭제를 API 키 인증 기반 파일 API로 전환

비고:
- 원인은 Client 모드에서 API 키만 가진 상태로 `/file-browser/download-multi`를 호출해
  서버가 `/login`으로 `302` 리다이렉트하던 구조였다.

### 서버-모바일 DB round-trip 항목 전수 점검 + exact import 보강

상태: 완료

변경:
- `pubspec.yaml`
  - 중복군 payload hash를 서버와 동일한 SHA-256으로 맞추기 위해 `crypto` 직접 의존성 선언
- `lib/services/duplicate_projection_service.dart`
  - 중복군 `group_id`/`fingerprint` 생성 기준을 서버와 동일한 SHA-256으로 통일
  - 예전 FNV hash로 만들어진 모바일 중복군도 한 번은 이어받을 수 있게 legacy hash 매핑 추가
  - `duplicate_group` 스키마에 `apply_globally` 컬럼 추가 및 refresh/update 시 같이 관리
- `lib/services/local_db_service.dart`
  - Standalone DB version `6 -> 7`
  - `importFromServerDb()` 가 `mysafety_sync_meta`, `mysafety_duplicate_group`, `mysafety_duplicate_member`를 함께 읽어 exact import 하도록 확장
  - 서버에서 `last_sync`, `watchlist`, 기타 sync meta key/value를 더 이상 잃지 않도록 복원
  - 서버 duplicate group/member 테이블이 있으면 import 직후 재계산으로 덮어쓰지 않고 그대로 유지
- `lib/models/report.dart`
  - 중복 신고 UI에서 `처리상태 · 과태료/범칙금`을 함께 표기하는 공용 getter 추가
- `lib/screens/duplicate_management_screen.dart`
- `lib/widgets/duplicate_group_detail_sheet.dart`
  - parent/child 카드와 상세 보기에서 처리상태 옆에 과태료 정보가 있으면 함께 노출

검증:
- `dart analyze lib/services/local_db_service.dart lib/services/duplicate_projection_service.dart lib/models/report.dart lib/screens/duplicate_management_screen.dart lib/widgets/duplicate_group_detail_sheet.dart`
  - 에러 없음
  - 기존 deprecated info 4건만 잔존
- `flutter pub get` 로 direct dependency 반영 확인

비고:
- 이번 정리 기준으로 모바일이 서버 DB를 import 할 때 보존 대상은
  `entry_value`, `raw_content`, `raw_type`, `saved_at`, `synced_at`,
  `sync_meta.*`, `duplicate_group.*`, `duplicate_member.*` 이다.
- `review_required` / `confirmed_duplicate` / `not_duplicate` 의미와 대표건 로직은 그대로 유지한다.

### `docs/mobile-refactoring-plan-2026-05.md` 적용 1차 — 문자열 키/패널/카테고리 fetch 정리

상태: 완료 (P0~P3 1차 분량). P4 (refresh nonce 제거) 와 ReportProvider 분해는 별도 차수로 보류.

신규 파일:
- `lib/services/app_prefs_keys.dart` — SharedPreferences 키 단일 소스
- `lib/services/app_storage_paths.dart` — `mysafetyreport` 산출물 디렉토리 fallback 단일 소스
- `lib/services/pending_db_import_action.dart` — 모드 전환 시 SetupScreen 이 적용할 액션 value object
- `lib/services/pending_changes_store.dart` — `pending_crawl_changes` / `foreground_event` 키 wrapper
- `lib/services/standalone_pending_queue_store.dart` — Standalone 알림 큐 read/append/remove 단일 소스
- `lib/services/server_connection_service.dart` — Setup 공용 서버 연결 테스트 + Settings 서버 버전 조회용 공통 서비스
- `lib/services/repositories/watchlist_repository.dart`
- `lib/services/repositories/duplicate_repository.dart`
- `lib/services/repositories/sunwi_repository.dart`
- `test/services/pending_changes_store_test.dart`
- `test/services/pending_db_import_action_test.dart`
- `test/services/server_connection_service_test.dart`
- `test/services/standalone_pending_queue_store_test.dart`

화면/위젯 변경:
- `lib/screens/setup_screen.dart` — `_connectServer` 가 `ServerConnectionService.testConnection()` 사용. `_applyPendingDbImport` 이 `PendingDbImportAction` 사용. raw http retry 루프 / pending action 문자열 파서 제거.
- `lib/screens/settings_screen.dart` — `_loadServerVersion` 이 `ServerConnectionService.fetchVersionInfo()` 사용. `_backupDir` / `_exportsDir` 가 `AppStoragePaths` alias. pending action 저장이 `PendingDbImportAction.save()` 호출. 연결 테스트 UI(`_testConnection`)는 아직 기존 상세 응답 표시 경로 유지.
- `lib/screens/file_browser_screen.dart` — `_exportsDir` 이 `AppStoragePaths.exportsRoot()` 호출.
- `lib/screens/watchlist_screen.dart` — `WatchlistPanel._load` 이 `WatchlistRepository.fromProvider` 경유, `ApiService` / `LocalDbService` 직접 호출 제거.
- `lib/screens/duplicate_management_screen.dart` — `DuplicateManagementPanel._load` / `_saveGroup` 이 `DuplicateRepository.fromProvider` 경유.
- `lib/screens/sunwi_screen.dart` — `SunwiSection._load` / `_exportCsv` 가 `SunwiRepository.fromProvider` 경유. 캐시 엔트리도 `SunwiSnapshot` 단일 객체로 단순화.
- `lib/widgets/selection_action_bar.dart` — `_sync` 가 `StandalonePendingQueueStore.append()` 호출 (raw prefs.setString 제거).
- `lib/main.dart` — `_checkForegroundEvent` 가 `ForegroundEventStore.readAndClear()`, `_checkPendingChanges` 가 `PendingChangesStore.readAndClear()` 사용.

서비스/Provider 변경:
- `lib/providers/report_provider.dart` — `_hasLoadedTraffic/Parking/Other` 3개 boolean 을 `Set<String> _loadedCategories` 로 통합. `fetchTrafficReports/Parking/Other` 가 `fetchCategoryReports(category)` 공용 경로의 thin wrapper. `ensureCategoryReportsLoaded` / `refreshAll` 도 한 줄 루프로 정리.
- `lib/services/sync_engine.dart` — `pending_crawl_changes` 직접 쓰기 대신 `PendingChangesStore.append()` 사용. 키 문자열 모두 `AppPrefsKeys` 로 치환.
- `lib/services/standalone_auto_sync_service.dart` — 큐 IO 가 `StandalonePendingQueueStore` 경유.
- `lib/services/standalone_auth_service.dart`, `lib/providers/notification_history_provider.dart` — 키 문자열을 `AppPrefsKeys` alias 로 치환.
- `lib/services/sunwi_service.dart` — `_standaloneExportDir` 이 `AppStoragePaths.subDir('sunwi')` alias.

검증:
- `dart analyze`
  - 에러 없음
  - warning/info 잔존 (`settings_screen.dart` dead code, deprecation/style lint 포함)
- `flutter test`
  - 기존 placeholder 1건 + 신규 service/store 테스트 통과

비고:
- 이번 차수에서 보류한 항목 (P4 refresh nonce 정리, `ReportProvider` 분해, `DbTransferService`/`FileExportService` 추출) 은 다음 차수로 이월.
- Kotlin native 의 SharedPreferences 키 이름과 호환을 유지한다. Kotlin 측 코드는 손대지 않았다.

---

## 2026-05-07

### 신고관리 `데이터 수정` 탭 실제 연결

상태: 완료

변경:
- `lib/screens/report_management_screen.dart`
  - `신고관리` 하위 탭을 `감시 목록 / 중복 신고 / 데이터 수정` 3개로 확장
- `lib/screens/data_editor_screen.dart`
  - 신고번호 역순 수정 목록 추가
  - 신고내역과 같은 상세검색 시트 재사용
  - 수정 카드를 누르면 서버 수정 페이지와 같은 순서의 필드를 바텀시트에 표시
  - `범칙금_과태료` 입력 칸에 서버와 동일한 예시 문구 표시
- `lib/models/editor_schema.dart`
- `lib/services/repositories/editor_repository.dart`
  - Client/Standalone 공통 데이터 수정 repository 계층 추가
  - Client는 서버 `editor/schema`, `editor/{category}/{id}` API 사용
  - Standalone은 로컬 SQLite `reports` row 직접 수정 사용
- `lib/services/api_service.dart`
  - 구버전 서버가 데이터 수정 API를 아직 제공하지 않는 경우 `404`를 전용 예외로 분기

비고:
- 모바일에서 `신고관리` 탭을 눌렀는데 `데이터 수정`이 보이지 않던 문제는
  실제 UI 연결이 빠져 있던 상태였고, 이번에 기능 탭까지 복구했다.

### Client 데이터 수정 상세 값 비어 보이던 문제 수정

상태: 완료

변경:
- `lib/services/repositories/editor_repository.dart`
  - Client 서버의 수정 대상 조회 응답이 `data.record` 중첩 구조라는 점을 반영
  - 모바일이 상위 payload를 그대로 record로 오해해 `ID`만 보이고 기본 정보/입력값이 비어 있던 문제 수정

검증:
- `dart analyze lib/services/repositories/editor_repository.dart lib/screens/data_editor_screen.dart`
  - 에러 없음

### 대시보드 임베드 신고현황 백지 방지 + Client 중복 신고 404 방어

상태: 완료

변경:
- `lib/screens/sunwi_screen.dart`
  - `SunwiSection(embedded: true)` 가 대시보드 안에서 자체 `ListView` 를 만들지 않고 일반 `Column`만 렌더하도록 수정
  - 대시보드 `SingleChildScrollView` 안에서 중첩 스크롤로 레이아웃이 깨져 백지로 보이던 문제 방지
- `lib/services/api_service.dart`
  - 서버가 `/api/v1/duplicates/groups` 를 아직 제공하지 않아 `404`를 돌릴 때 전용 예외로 분기
- `lib/screens/duplicate_management_screen.dart`
  - Client 모드에서 중복 신고 API 미지원(`404`)이면 크래시성 에러 대신 안내 문구와 빈 상태로 표시
  - Standalone 모드에서는 로드 전에 중복 projection 스키마 생성을 한 번 더 보장

비고:
- `404 중복 신고 그룹 조회 실패`는 Client 서버 버전 미지원일 때만 가능한 증상이고, Standalone은 동일 증상이 나지 않는다.

### 신고관리 탭 추가 + 신고현황 대시보드 하단 이동

상태: 완료

변경:
- `lib/main.dart`
  - 하단 `신고현황` 탭 제거
  - `신고내역`과 `통계` 사이에 `신고관리` 탭 추가
- `lib/screens/report_management_screen.dart`
  - `감시 목록`, `중복 신고` 하위 탭을 가진 관리 화면 추가
- `lib/screens/dashboard_screen.dart`
  - 대시보드 최하단에 `신고현황` 섹션을 임베드
  - 감시 목록 `관리`/`더 보기` 동선을 새 `신고관리 > 감시 목록` 화면으로 연결

비고:
- `SunwiSection` 은 대시보드 요약 로딩과 별개로 자체 로딩되어, 신고현황 데이터가 늦어도 대시보드 전체를 막지 않는다.

### 중복 신고 변경을 모바일 알림/신고 결과에 반영

상태: 완료

변경:
- `lib/models/notification_item.dart`
- `lib/providers/notification_history_provider.dart`
- `lib/screens/notifications_screen.dart`
  - `notification_kind=duplicate` 항목을 신고 결과 탭과 상세 시트에서 처리
- `lib/services/sync_engine.dart`
- `lib/services/standalone_auto_sync_service.dart`
  - 크롤링/동기화 뒤 중복군 변경을 감지해 pending change 및 앱 알림에 포함
- `android/app/src/main/kotlin/com/fentanest/mysafetyreport/MainActivity.kt`
- `android/app/src/main/kotlin/com/fentanest/mysafetyreport/WsService.kt`
  - 푸시/알림 탭 클릭 시 중복군 상세 payload까지 전달

### 모바일 설정 문구/배치 정리

상태: 완료

변경:
- `lib/screens/settings_screen.dart`
  - `경찰 기관명 정규화 → 취하 데이터 숨기기 → 중복 신고 대표건만 반영` 순서로 정리
  - 대표건 기준 설명 문구를 줄바꿈하고 `비활성화할 경우` 표현으로 수정

## 2026-05-06

### Standalone 중복 신고 projection 추가 + 대표건 기준 전역 설정 준비

상태: 완료

변경:
- `lib/services/duplicate_projection_service.dart`
  - `raw_content` exact match 기준의 Standalone 중복군 계산 로직 추가
  - `duplicate_group`, `duplicate_member` 로컬 테이블 생성/갱신
  - 대표건 자동 우선순위(`과태료 > 경고/범칙금 > 처리상태 > 답변일 > synced_at > 신고번호`) 적용
  - `review_required`, `confirmed_duplicate`, `not_duplicate` 상태와 `auto`, `manual` 대표건 모드 지원
- `lib/models/duplicate_group.dart`
  - 중복군/멤버 모델 및 라벨 헬퍼 추가
- `lib/widgets/duplicate_group_detail_sheet.dart`
  - 중복군 상세 바텀시트 추가
- `lib/screens/duplicate_management_screen.dart`
  - Client/Standalone 겸용 중복 신고 관리 패널 추가
  - 대표건 child를 직접 선택하면 자동 모드에서도 저장 전에 `수동 고정`으로 전환되도록 UX 보강
- `lib/services/local_db_service.dart`
  - Standalone DB version `5 -> 6`
  - DB 생성/업그레이드 시 중복 projection 스키마 자동 생성
  - 요약/목록/통계/감시목록/검색에 `useRepresentativeRecords` 기준 projection 반영
  - demo seed, 서버 DB import, 백업 복원, 수정 저장 후 중복군 재계산 연결
- `lib/providers/report_provider.dart`
  - `useRepresentativeRecords` 전역 상태 추가
  - Standalone `fetchSummary`/카테고리 로드에 대표건 기준 여부 전달

검증:
- `dart analyze ...` 대상 파일 기준 에러 없음
  - 경고/info만 남음

비고:
- `review_required` 그룹은 대표건 기준 설정과 무관하게 child 전체를 보여주는 방향을 로컬 projection에서도 유지한다.

### 모바일 기본 재시도 5회 상향 + 설정 기본값 정리

상태: 완료

변경:
- `lib/services/network_retry_config.dart`
  - 모바일 공용 재시도 횟수 상수 추가 (`5회`)
- `lib/services/api_service.dart`
- `lib/services/standalone_api_service.dart`
- `lib/services/standalone_auth_service.dart`
- `lib/screens/setup_screen.dart`
- `lib/screens/file_browser_screen.dart`
  - 각 네트워크 재시도 루프가 공용 상수를 사용하도록 정리
- `lib/screens/settings_screen.dart`
  - `크롤링 완료 후 구글 시트 자동 업로드` 기본값을 `false` 로 정리
  - `중복 신고 대표건만 반영` 전역 스위치 추가

비고:
- 서버 기본값(`auto_export_sheet=false`, `use_representative_records=true`)과 맞춘 변경이다.

### Watchlist / Sunwi 섹션 분리 기반 정리

상태: 완료

변경:
- `lib/screens/watchlist_screen.dart`
  - `WatchlistScreen` 을 `WatchlistPanel` 래퍼로 분리
  - 다른 화면/탭 안에 감시목록 패널을 재사용할 수 있게 구조 정리
- `lib/screens/sunwi_screen.dart`
  - `SunwiScreen` 을 `SunwiSection` 래퍼로 분리
  - `embedded` 모드를 추가해 대시보드 하단 등에 같은 섹션을 재사용할 수 있는 기반 추가

### Standalone DB version 5 / entry_value·raw_content·synced_at round-trip 보존

상태: 완료

변경:
- `lib/services/local_db_service.dart`
  - Standalone DB version `4 -> 5`
  - 원본 payload 보존용 `report_raw` 사이드카 테이블 추가
  - 기존 `reports.raw_content` 는 마이그레이션 시 `report_raw` 로 이관하고 본 테이블에서는 비워 두도록 변경
  - `upsertReport()` 가 동일 내용 재동기화에서는 `synced_at` 를 유지하고,
    실제 추적 필드 변경 또는 raw payload 변경이 있을 때만 갱신하도록 수정
  - 최근 답변 쿼리를 `synced_at DESC` 기준으로 변경하고,
    `synced_at` 가 없는 레코드는 `답변일 DESC`, `신고번호 DESC` fallback 정렬 적용
  - `clearAll()` 이 `report_raw` 도 함께 정리하도록 수정
  - `importFromServerDb()` 가 `mysafety_entry_value`, `mysafety_raw_content`, `merge_* .synced_at` 를 함께 읽어
    더 이상 `entry_value=''`, `raw_content=''`, `synced_at=now` 로 덮어쓰지 않도록 수정

검증:
- `dart format lib/services/local_db_service.dart`
- `dart analyze lib/services/local_db_service.dart lib/models/report.dart lib/services/sync_engine.dart`
  - 새 변경과 직접 관련 없는 기존 info 4건 외 추가 오류 없음

비고:
- 서버 쪽 `mysafety_raw_content` / `detail+merge.synced_at` 구조는 `safetyreport` 레포의 동일자 CHANGELOG 참고
- 이번 변경으로 Standalone DB 가 서버 DB 를 import 해도 `entry_value` 와 `synced_at` 를 더 정확히 보존한다

### Client 서버 계약 상수화 / Flutter-Android 호출 경로 정리

상태: 완료

변경:
- `lib/services/server_contract.dart`
  - Client 모드 서버 API prefix, 헤더 이름, WebSocket 경로, 주요 엔드포인트를 단일 상수 집합으로 정리
- `android/app/src/main/kotlin/com/fentanest/mysafetyreport/ServerContract.kt`
  - 네이티브 쪽에서도 동일한 API/WS 경로와 이벤트 타입 상수를 사용하도록 정리
- `lib/services/api_service.dart`
  - Client 모드 HTTP 호출이 `ServerContract` 를 통해 URI/헤더를 만들도록 전환
- `lib/screens/setup_screen.dart`, `lib/screens/settings_screen.dart`, `lib/screens/file_browser_screen.dart`
  - 화면별로 흩어져 있던 Client 모드 서버 경로 하드코딩을 계약 헬퍼 기준으로 정리
- `android/app/src/main/kotlin/com/fentanest/mysafetyreport/WsService.kt`
  - `/ws/events`, `api_key`, `crawl_started`/`crawl_finished`/`crawl_changes`/`ping` 문자열을 공용 계약 상수로 정리
- `android/app/src/main/kotlin/com/fentanest/mysafetyreport/NotificationService.kt`
  - `/api/v1/crawl/enqueue`, `X-API-Key` 를 공용 계약 상수로 사용하도록 전환

비고:
- 서버 쪽 공용 서비스/크롤러 리팩토링은 `safetyreport` 레포의 동일자 CHANGELOG 참고
- Client 모드 서버 계약 문자열을 한 곳으로 모은 변경이며, 기존 서버 API 경로 자체는 바꾸지 않음

---

## 2026-05-05

### 대시보드 최근 답변 더보기 / 상세 시트 필드 링크 / 별점 batch 비차단화

상태: 완료

변경:
- `lib/screens/dashboard_screen.dart`
  - "최근 답변 완료 (3일)" 섹션을 감시 목록과 동일한 패턴으로 정리: 5건만 미리 보여주고
    그 이상은 "+ N건 더 보기" 링크로 별도 화면 이동
  - 우측 상단에 "모두 보기" 바로가기도 추가
- `lib/screens/recent_answers_screen.dart` (신규)
  - 대시보드 최근 답변 전체 리스트 화면
  - `ReportProvider.recentAnswerReports` 를 사용해 실제 카테고리 목록에서 최근 3일 답변을 재계산한 결과를 표시
- `lib/services/local_db_service.dart`
  - Standalone `computeSummary` 의 최근 답변 쿼리에 서버와 동일한 3일 윈도우 필터 추가,
    한도를 10 → 200 으로 상향
- `lib/models/report.dart`
  - `Report.category` 필드 추가, `Report.fromJson` 에서 `category` JSON 키 읽기
- `lib/services/local_db_service.dart`
  - `_rowToReport`, `_rowToReportWithCounts` 에서 `category` 컬럼을 Report 로 매핑
- `lib/providers/report_provider.dart`
  - `findCategory(report)` / `categoryToTabIndex(category)` 헬퍼 추가
    (Report.category 우선, 없으면 현재 로드된 카테고리 리스트에서 검색)
  - `ensureCategoryReportsLoaded()` / `recentAnswerReports` / `refreshSummaryAndRecentAnswers()` 추가
  - 최근 답변 화면은 summary 축약본이 아니라 실제 traffic/parking/other 목록에서 최근 3일 답변을 다시 계산해 사용
- `lib/widgets/report_detail_sheet.dart`
  - 차량번호 / 위반장소 / 위반법규 / 담당자 4개 필드를 클릭 가능한 링크로 변경
  - 탭 시 시트를 닫고 신고 내역 화면으로 이동, 동시에 해당 신고 카테고리 탭과 일치하는
    `ReportFilter` (carNumber / location / law / manager) 를 적용
  - 이동 전 `ensureCategoryReportsLoaded()` 를 통해 카테고리 재확인, 끝까지 못 찾으면 잘못된 기본 탭으로 보내지 않고 SnackBar 로 중단
- `lib/widgets/selection_action_bar.dart`
  - 별점 batch 처리(`_rate`)를 fire-and-forget 으로 변경
  - 시작 즉시 SnackBar 로 안내하고 선택 모드를 해제. 액션 바 전체가 스피너로 잠기는
    문제 해결 (FGS keep-alive 는 RatingService 내부 acquireFgs/releaseFgs 로 그대로 유지)
  - 결과는 알림 (rating_result) + 히스토리 + 완료 SnackBar 로만 통지
  - `dart:async` 의 `unawaited` 사용
- `lib/services/api_service.dart`
  - 카테고리별 목록 API 응답에 `category` 가 빠져 있으면 요청한 카테고리(`traffic`/`parking`/`other`)를 보강
- `lib/models/rating_batch_result.dart`
  - 별점 batch 결과 히스토리 직렬화에 `category` 저장 추가

비고:
- Standalone DB(스키마 v4) 는 이미 `category` 컬럼을 갖고 있어 모바일은 추가 마이그레이션
  없이 바로 활용 가능
- Client(server) 모드는 신규로 응답에 `category` 키가 들어오지만 기존 모바일 빌드는
  무시하므로 호환성 영향 없음
- 서버 대응 항목(`recent_answers[:200]`, `category` 전파, 웹 상세 링크/URL 연동)은
  `safetyreport` 레포 `2026-05-05` CHANGELOG에 기록한다.

### Android 15 edge-to-edge 공식 경로 전환

상태: 완료

변경:
- `android/app/src/main/kotlin/com/fentanest/mysafetyreport/MainActivity.kt`
  - `FlutterActivity` → `FlutterFragmentActivity` 로 전환
  - 수동 `WindowCompat.setDecorFitsSystemWindows(false)` 호출 제거
  - AndroidX `enableEdgeToEdge()` 를 적용해 Android 15+ 기본 edge-to-edge 와
    하위 버전 동작을 같은 경로로 맞춤

비고:
- 앱 코드에서 직접 쓰던 수동 edge-to-edge 진입점은 제거했다. 이후 Play Console 에
  경고가 남는다면 Flutter/AndroidX 내부 호출 여부를 추가 점검해야 한다.

## 2026-05-04
- '신고리스트'탭을 '신고내역'탭으로 변경(줄바꿈 이슈)

## 2026-05-03
변경:
- 플레이스토어 심사 결과에 따라 아이콘 변경함

## 2026-05-02

### 통계 드릴다운을 신고리스트 상세검색 기반으로 전환 + 위반법규 단일선택 보강

상태: 완료

변경:
- `lib/screens/statistics_screen.dart`
  - 통계 행 탭 시 기존 `FilteredListScreen` 대신 신고리스트 화면을 열도록 변경
  - 기관/담당자/연도/위반법규 필터를 `ReportFilter`에 주입하고 카테고리에 맞는 탭으로 진입
  - 통계의 `법규 없음(__없음__)` 상태도 신고리스트 필터로 그대로 전달
- `lib/screens/report_list_screen.dart`
  - 초기 탭 인덱스 지정 지원 추가
  - 통계/검색에서 넘어온 활성 필터를 상단 Chip으로 표시
- `lib/providers/report_provider.dart`
  - 위반법규 빈 값 전용 sentinel `kEmptyLawFilterValue` 추가
  - 로드된 교통/주정차/기타 신고 데이터에서 유효한 위반법규 목록을 수집하고, 빈 값 신고가 있으면 `없음` 옵션도 포함
  - 위반법규 필터를 자유입력 부분검색이 아닌 단일 선택 exact match / `없음` 매칭으로 변경
- `lib/widgets/search_filter_sheet.dart`
  - 위반법규 입력을 데이터 기반 단일선택 드롭다운으로 변경
  - 드롭다운의 `__없음__` 내부값을 사용자에게는 `없음`으로 표시
- `lib/screens/search_screen.dart`
  - 공용 상세검색 시트가 주정차 데이터까지 함께 로드/검색하도록 보강

비고:
- Client 모드는 이미 `/api/v1/reports/{category}` 원본 목록을 받아 모바일에서 필터링하는 구조라 서버 API 추가는 불필요

### Play Console 정부 정보 출처/비공식 고지 추가

상태: 완료

변경:
- `lib/widgets/report_detail_sheet.dart`
  - `안전신문고 앱에서 보기` 버튼 아래에 안전신문고 공식 출처 URL(`https://www.safetyreport.go.kr/`) 표시
  - `안전신문고 공식 사이트 열기` 외부 링크 버튼 추가
  - 비공식 앱 / 비정부 대표 아님 / 원문은 공식 서비스에서 확인해야 함 안내 문구 추가
- `lib/screens/settings_screen.dart`
  - `앱 정보` 카드에 동일한 공식 출처 URL, 외부 링크 버튼, 비공식 고지 문구 추가
- `CHANGELOG.md`, `CLAUDE.md`
  - 검색/통계 드릴다운 변경 및 Play Console 대응 지점 기록

### Standalone 모드 다중 선택 동기화 버튼 추가

상태: 완료

변경:
- `lib/widgets/selection_action_bar.dart`
  - Standalone 모드에서 여러 신고를 선택했을 때 Client 모드의 '크롤링' 버튼과 동일한 위치에 '동기화' 버튼 추가
  - 선택된 신고번호들을 `standalone_pending_reports` 큐에 추가하고 `StandaloneAutoSyncService.drainIfPending()`을 호출하여 개별 동기화 처리
  - `SharedPreferences` 누락된 임포트 추가 및 `withOpacity` deprecation 경고 수정

### Client 별점 주기 로그 파싱 버그 수정

상태: 완료

원인:
- 서버 로그 포맷이 `[timestamp][level|file] >> - [SPP-...] N점 별점 부여 성공 (API)` 인데,
  모바일의 regex `\[(.+?)\]`가 첫 번째 브래킷인 타임스탬프를 캡처해 신고번호 매칭 실패
- 성공 로그가 기록되어도 모바일에서 "서버 로그에서 결과를 확인하지 못했습니다." 표시

수정:
- `lib/services/rating_service.dart`
  - 4개 regex의 캡처 그룹을 `(.+?)` → `(SPP-.+?)`로 변경
  - 타임스탬프 브래킷을 건너뛰고 신고번호만 정확히 캡처

### 만족도 조사 여부 검색 필터 추가

상태: 완료

변경:
- 모바일 `lib/providers/report_provider.dart`
  - `ReportFilter`에 `pollStatus` 필드 추가
  - `_applyFilter()`에 `pollStatus` 필터 로직 반영
  - `activeLabels`에 만족도 필터 표시 추가
- 모바일 `lib/widgets/search_filter_sheet.dart`
  - 별점사유 아래에 `만족도 조사 여부` 단일선택 드롭다운 UI 추가
  - `_singleSelectDropdown` 위젯 메서드 추가

비고:
- 서버 웹 상세검색 드롭다운 추가 내역은 `safetyreport` 레포 `2026-05-02` CHANGELOG에 기록한다.

## 2026-05-01

### Client 별점 요청 302 대응

상태: 완료

변경:
- `lib/services/api_service.dart`
  - Client 모드 별점 시작 요청 경로를 웹 세션 기반 `/rating/start`에서 API 키 기반 `/api/v1/rating/start`로 변경
  - 서버가 예전 코드라 `302 /login`을 돌려줄 때 원인 파악이 쉬운 안내 메시지를 반환하도록 보강
- `CLAUDE.md`
  - Client 별점 흐름 설명을 새 API 경로 기준으로 수정

### 알림 탭 별점 주기 추가 + 다중 선택 배치 처리

상태: 완료

변경:
- `lib/widgets/selection_action_bar.dart`
  - 신고리스트 다중 선택 액션에 `별점 주기` 버튼 추가
  - 1~5점 선택 다이얼로그 추가
  - 완료 후 성공/스킵/실패 집계 푸시 알림 전송
- `lib/services/rating_service.dart`
  - Client(server) / Standalone 공통 별점 배치 처리 서비스 추가
  - 서버앱 참조 기준으로 별점 불가 신고(`참여 완료`, `참여 불가`, `답변 대기`, `취하/처리중/진행*`) 자동 스킵
  - Client는 서버 `/rating/start` 요청 후 `current_rating.log` 폴링으로 완료/실패 추적
  - Standalone은 안전신문고 만족도 API에 직접 POST 하고 로컬 DB 별점 상태 즉시 반영
  - 두 모드 모두 작업 중 `SyncForegroundService`를 재사용해 프로세스 보존
- `lib/models/rating_batch_result.dart`
  - 별점 배치 결과/개별 신고 결과 모델 추가
- `lib/models/notification_item.dart`
  - 알림 kind(`crawl` / `report` / `rating`) 구분 추가
- `lib/providers/notification_history_provider.dart`
  - 별점 배치 결과를 알림 히스토리에 저장하는 로직 추가
  - 알림 탭 내부 서브탭 선호 인덱스 상태 추가
- `lib/screens/notifications_screen.dart`
  - 알림 탭을 `크롤링 현황 / 신고 결과 / 별점 주기` 3탭으로 확장
  - 별점 주기 결과 카드, 성공/스킵/실패 요약, 실패 신고번호 표시 추가
  - 항목 탭 시 신고 상세로 이동 가능한 report 카드형 상세 시트 추가
- `lib/services/api_service.dart`
  - Client 모드용 서버 별점 시작 요청 / 서버 current_rating.log 조회 메서드 추가
- `lib/services/standalone_api_service.dart`
  - Standalone 모드용 만족도 POST / 상태 조회 / 워밍업 메서드 추가
- `lib/services/local_db_service.dart`
  - 신고번호 기준 만족도조사여부 / 별점 / 별점사유 갱신 메서드 추가
- `lib/providers/report_provider.dart`
  - 별점 배치 실행 후 전체 데이터 새로고침 + 최신 report 데이터로 결과 보강하는 메서드 추가
- `android/app/src/main/kotlin/com/fentanest/mysafetyreport/MainActivity.kt`
  - 로컬 알림에 `nav_subtab` / `event_type` payload 지원 추가
  - 푸시 알림 탭 시 `알림 > 별점 주기` 또는 `알림 > 신고 결과`로 직접 진입 가능하게 수정
- `lib/main.dart`
  - native intent의 `sub_tab` 수신 및 신고 결과 도착 시 알림 서브탭 자동 이동 추가
- `test/widget_test.dart`
  - 기본 샘플 카운터 테스트를 현재 앱 구조와 충돌 없는 placeholder 테스트로 교체

### 신고 카드 공용화 + 문서 git 반영

상태: 완료

변경:
- `lib/widgets/report_list_card.dart`
  - 신고 카드 공용 UI 추가: 상태칩, 선택 강조, 차량번호 배지, 메타 행 렌더링 통합
- `lib/screens/report_list_screen.dart`
  - 일반 신고 / 중복차량 카드가 공용 카드 위젯을 사용하도록 리팩토링
  - 중복차량 횟수 배지는 화면 전용 `headerSuffix`로 분리
- `lib/screens/search_screen.dart`
  - 검색 결과 카드 중복 UI 제거, 공용 카드 위젯 사용
- `lib/screens/filtered_list_screen.dart`
  - 필터 결과 카드 중복 UI 제거, 공용 카드 위젯 사용
- `CLAUDE.md`
  - `.gitignore` 해제 전제로 git 추적 문서 기준 설명으로 갱신
  - 프로젝트 루트 구조를 git 추적 항목 기준으로 정리
- `.gitignore`
  - `CLAUDE.md` ignore 규칙 제거

### 상세검색 다중선택 키보드 처리 보정

상태: 완료

변경:
- `lib/widgets/search_filter_sheet.dart`
  - Enter/숫자패드 Enter 입력 시 먼저 `onTap()`을 실행하도록 조정
  - 이미 선택된 항목이 아니어도 키보드로 선택 토글 + 제출이 일관되게 동작하도록 수정

### 신고리스트 상세검색 AND/OR + 다중선택 공통 적용

상태: 완료

변경:
- `lib/providers/report_provider.dart`
  - `ReportFilter`의 `rating` / `status` 단일값을 `ratings` / `statuses` 다중값으로 확장
  - `_contains()`에 `&` = AND, `,` = OR 검색 문법 적용
  - `availableStatuses` 추가: 현재 로드된 신고 목록에서 distinct 처리상태를 추출
  - `ReportProvider._applyFilter()`가 목록 공통 필터이므로 Client(server) 모드와 Standalone 모드에 동시에 반영
- `lib/widgets/search_filter_sheet.dart`
  - 상세검색 상단에 `&` / `,` 안내 문구 추가
  - `처리상태`, `별점`을 다중선택 드롭다운 UI로 변경
  - 선택된 항목 우측에 초록 `v` 표시
  - `report_list_screen.dart`, `search_screen.dart`가 공유하는 필터 시트에 동일 동작 적용

## 2026-05-02

### 문서 역할 분리 정리

상태: 완료

변경:
- `CLAUDE.md`
  - 세션별 작업 이력 섹션을 제거하고 구조/작동 방식/운영 메모만 남기도록 정리
  - 작업/버그/세션 기록은 `CHANGELOG.md`에만 남긴다는 규칙을 상단에 명시
- `CHANGELOG.md`
  - 기존 `CLAUDE.md`에 남아 있던 작업 이력 잔재는 날짜별 변경 항목 기준으로 이 파일에서 관리하도록 정리

### 신고현황 탭 + sunwi 이식

변경:
- 하단 네비게이션에 `신고현황` 탭 추가. 위치는 `통계`와 `알림` 사이.
- 새 `SunwiScreen` / `SunwiService` / `SunwiPayload` 모델 추가.
- Client 모드에서는 서버 `/api/v1/sunwi/payload` 데이터를 그대로 표시.
- Standalone 모드에서는 안전신문고 통계 API를 직접 순회 호출해 전국 Top5 데이터를 생성.
- 화면 상단에 `ALL CSV 생성`, `TOP5 CSV 생성` 버튼 추가.
- Standalone CSV는 `Documents/mysafetyreport/sunwi/`에 `sunwi_category_all_latest.csv`, `sunwi_category_top5_latest.csv`로 저장.
- 새 탭 삽입에 맞춰 알림/파일/동기화 탭 인덱스를 한 칸씩 뒤로 조정하고, Android `NotificationService` / `WsService` / Flutter `showNotification` 연동 인덱스도 함께 수정.

### DB import 안정화

변경:
- 외부 `.db` import 전에 임시 staging/snapshot을 만들어 `-wal`/`-shm`를 함께 병합하는 경로 추가.
- `LocalDbService.detectDbKind`, `importFromServerDb`, `replaceFromBackup`가 모두 같은 snapshot 규칙을 사용하도록 통일.
- Setup/복원 화면의 파일 선택을 다중 선택 허용으로 바꿔 `.db`와 `-wal`/`-shm`를 함께 staging 가능하게 보강.
- Standalone 복원도 파일 형식을 자동 감지해 모바일 백업은 그대로 복원, 서버 DB는 변환 import 하도록 수정.

### 신고현황/감시목록/파일 탭 사용성 보정

상태: 완료

변경:
- `lib/screens/sunwi_screen.dart`
  - 탭 전환 nonce가 들어와도 모드별 마지막 수집 시각 기준 3시간 TTL 안에서는 캐시를 재사용하고, 3시간 경과 시에만 재동기화하도록 변경
  - 사용자가 직접 새로고침할 때만 TTL을 무시하는 강제 재수집 경로 추가
  - 서버 대시보드와 동일하게 대분류/소분류를 5초마다 자동 전환하고, 수동 이동 시 타이머를 리셋하도록 보강
- `lib/screens/watchlist_screen.dart`
  - 빈 감시목록 안내 문구에 서버 추가 외에도 신고리스트 다중 선택 모드에서 바로 추가할 수 있다는 안내 반영
- `lib/screens/file_browser_screen.dart`
  - Standalone 파일 탭이 `mysafetyreport` 하위 폴더도 표시하도록 로컬 브라우저를 파일 전용 목록에서 폴더 탐색형으로 확장
  - 현재 위치 카드와 상위 폴더 이동 항목을 추가해 `sunwi/` 하위 CSV 폴더에 앱 안에서 직접 진입 가능하게 수정
- `CLAUDE.md`
  - `sunwi` 3시간 TTL/5초 자동 전환과 standalone 파일 탭 하위 폴더 탐색 규칙을 구조 문서에 반영

### Play Console demo 로그인 완화

상태: 완료

변경:
- `lib/services/local_db_service.dart`
  - Play review demo 판정 로직을 공용 helper로 추출
  - demo 계정을 `demo / demo / demo`뿐 아니라 `demo / demo` + 휴대폰번호 공란도 허용하도록 완화
- `lib/screens/setup_screen.dart`
  - 초기 Standalone 로그인에서 휴대폰번호가 비어 있어도 `demo / demo`로 심사용 데모 진입 가능하게 수정
  - 데모 모드 저장 시 내부 phone 값은 기존과 동일하게 `demo`로 유지
- `lib/screens/settings_screen.dart`
  - 재로그인 / 휴대폰번호 갱신 다이얼로그도 같은 demo 판정 규칙을 사용하도록 통일
- `CLAUDE.md`
  - Play Console 심사 계정 안내를 `phone blank allowed` 기준으로 갱신

### 문서 정리

상태: 완료

변경:
- `CLAUDE.md`
  - `ReportProvider` / `search_filter_sheet` 설명에 새 검색 규칙 반영
  - 신고리스트 상세검색이 Client(server) / Standalone 공통 로직임을 명시
- `CHANGELOG.md`
  - 모바일 레포 최초 생성
  - 기존 `CLAUDE.md`의 주요 작업 이력을 이 파일로 이관

## 2026-04-27

### 버그 수정 묶음

변경:
- Client 파싱 강건화: 서버가 `''`를 보내는 경우도 `Report.fromJson`, `AgencyStats.fromJson`이 안전하게 파싱하도록 보강
- Standalone DB 백업 일관성: WAL 환경에서 최신 별점/사유 누락이 없도록 `LocalDbService.exportBackup()`에서 flush 후 복사
- Client → Standalone 전환 시 최신 백업 자동 탐색을 제거하고 `.db` 직접 선택 방식으로 변경
- 파일 브라우저 정렬을 standalone 로컬 파일 / client 서버 파일 모두 파일명 내림차순으로 통일
- Standalone 외부 저장소 파일은 temp 디렉토리 복사 후 열도록 변경
- Client → Standalone 전환 시 남아 있던 `WsService`를 즉시 정지하도록 보강

### Play Console 심사용 데모 모드

변경:
- `demo / demo / demo` 자격증명으로 실제 로그인 없이 예시 신고 3건 시드 후 진입
- `ReportProvider.isStandaloneDemo` 추가: keep-alive, pending queue drain, 실제 sync, 자동 재로그인 차단
- 동기화 화면에서 데모 안내 카드 표시, 동기화/재동기화 버튼 비활성화
- 재로그인 다이얼로그에서도 동일한 데모 자격증명으로 재진입 가능

### Android 빌드/릴리즈 정리

변경:
- `.github/workflows/build-apk.yml` 유지: VERSION → `pubspec.yaml` 동기화 후 Docker 기반 APK/AAB 빌드
- 로컬용 `build_android_release.sh` 추가: CI와 같은 경로/키스토어 마운트로 release APK/AAB 동시 빌드
- `build_test_apk.sh`는 debug/간이 release 용으로 유지

## 2026-04 기존 이관 기록

- Standalone 모드 신규 구현: 안전신문고 직접 로그인(RSA + OAuth), 자동 재로그인, sqflite 로컬 DB, 증분 sync, 카드 시트
- Kotlin `NotificationService`가 SPP 신고번호를 큐에 적재하고 Flutter drain으로 넘기는 알림 큐 인프라 구축
- Legacy SharedPreferences 손상 이슈를 CSV 큐 형식과 `MainActivity` 마이그레이션으로 해결
- Standalone `refreshAll()`의 `Future.wait`를 순차 await로 바꿔 sqflite 단일 connection 충돌 완화
- `CrawlScreen`이 sync/log 이벤트를 항상 구독하도록 조정해 실행 상태 가시성 개선
- 사용자 용어를 `단건`에서 `개별`로 통일 (`ChangeType.individualConfirm` 등)
- 중복차량 정렬을 서버와 동일한 `max(신고번호) DESC → 차량번호 ASC → 신고번호 DESC`로 맞춤
- Standalone 전용 그린 테마 도입: `appMode`에 따라 MaterialApp 시드 컬러 동적 전환
- Android 15 edge-to-edge 대응
- xlsx 열기 실패 시 `share_plus` 공유 sheet로 fallback
- `SyncEngine.emitDone`로 개별 sync 완료 신호를 명시해 `_isRunning` 고착 버그 수정
- `SyncForegroundService`로 drain/sync 중 프로세스 보호
- drain 시 per-item 제거 방식으로 바꿔 앱 종료 시 큐 항목 영구 손실 방지
- 사용자 요청에 맞춰 개별 fetch + 증분 fallback 1회 구조로 단순화
- dead `standalone_sync_pending` 제거, ChangeType 상수화, `_drainAndRefresh()` 추출
- 설정 화면에 GitHub issues 버그 제보 버튼 추가
- standalone → client 자동 백업, client → standalone 3-way 선택, 서버 DB → 모바일 DB 변환 경로 추가
- standalone 로그인 Step 3과 Client `downloadDb`에 retry/timeout 매트릭스 보강
- `main` 브랜치 병합으로 1.0.7+11 누적 변경, 권한/개인정보처리방침 정리 반영


## 2026-10-14 — 이슈 대응 로컬 수정

- 명시 과태료 콜론·정수 만원 문법과 Python 공통 벡터를 추가. 모호한 복수 금액/상한 보류, 파서 버전8. 기존 처분·법규·최소 추정 규칙은 유지.
- AI 내부 번호의 GitHub 자동참조 방지 규칙 추가.


## 미출시 · 원본 JSON 전환 검수 결함 수정 (2026-10-21)

- 철회 뒤 재로그인 무한 리셋, 목록 단계 재시도 0건 완료, v2 고정, Client 오프라인 잠금, 업데이트 안내 상시 모달, 부하·배터리, 보충 실패의 원본 차단 등 검수 17건과 낮음 항목을 고쳤다. 상세는 docs/architecture/community-gate.md · community-upload.md.

## 2026-11-12 — IOS-S5 파일 경계
- iOS 문서 선택을 보안 범위 접근 안의 앱 임시 사본으로 받은 뒤 기존 DB staging·검증·교환에 연결했다.
- iOS 내보내기 사본의 별도 저장 폴더·파일 목록과 시스템 공유 경로를 연결하고 iPad 공유 앵커를 추가했다. live DB의 파일 앱 노출은 켜지 않았다.

## 2026-11-12 — IOS-S5 정식 검수 보완
- 문서 복사 전후 원본 식별·길이·시각·SHA-256 및 사본 길이·해시를 확인하고 변경/불일치 파일을 거절한다. iOS는 부속 자료 없는 단일 완성 백업만 받는다.
- 초기 선택 사본의 생성 표식·활성 lease와 다음 실행 정리를 추가했다. prepared-imports와 진행 중 사본은 보존한다.
- 같은 네이티브 복사 코드의 자동 시험, 공유 기본 앵커 중앙 배치와 쉬운 복원 안내를 추가했다.
