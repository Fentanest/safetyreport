// optlink-4.9 CREATION-SCOPE §5 D228/D244/D246 OWNER intake reader (D).
//
// `OwnerLegacyIntake`(legacy_adoption.dart:35)를 실제 저장소에서 엄격 판독한다.
// 계약 `contracts/campaign-control-v2/INTAKE-COVERAGE.md`(정본 표) +
// `intake-source-coverage.json` creationScope49(서브소스 열거·neutral 규칙) +
// `CREATION-SCOPE.md` §5.0(D250 값 규칙)·§5.2(D246)·(Q3)(초기 스냅숏 고정).
// - 각 키는 present/absent/unreadable/malformed 중 하나다. 읽기 실패를
//   absent로 낮추지 않는다(집계: malformed > unreadable > present > absent).
// - 읽기만 한다. CommunityStore.open·마이그레이션·보수·기본값 0.
//   DB는 `openAppDatabase(readOnly)`로만 연다(F6 격리 fence 자동 적용).
// - 중립 판정은 계약 intakeValueRules 그대로다: D250 3종(게이트 neutral 상태·
//   denial pair·context neutral 행) + S2 2종(pending_login·consumed_callback
//   present-valid). 그 밖의 값·모르는 값·읽기 실패는 흔적(trace)/거절이다.
//   D252 consentedNotLinked 값(secure 세션·consent 기록·setup_progress·
//   processing identity·loginResidue 일체)은 never-bound intake에서 NOT_RUN이므로
//   present면 흔적이다(CREATION-SCOPE R8-4b).
// - 최초 판정은 입양 쓰기 전 스냅숏을 사용한다. 보호된 기록 경로는
//   처음 판독한 원본과 현재 파일 정체·주인·범위를 대조한다. 재개할 때는
//   PREPARED에 보존한 증거로 같은 연산을 확인한다.
//
// 통합 `legacy_adoption_gateway.dart`(통합 902f9bfd)의 `OwnerLegacyIntakeSource`
// 포트를 구현한다(통합 병합 때 `implements`를 붙였다): `Future<OwnerLegacyIntake> read(String logicalStore)`.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';

import '../../../services/app_prefs_keys.dart';
import '../../../services/app_version.dart';
import '../../notify/user_action_notifier.dart';
import '../../update_requirement.dart';
import '../../../services/app_storage_scope.dart';
import '../../../services/community_auth_config.dart';
import '../../../services/community_auth_service.dart';
import '../../../services/control_bootstrap_inspection.dart'
    show
        knownCommunityTablesForIntake,
        knownCommunityMetaKeysForIntake,
        knownCommunityMetaPrefixesForIntake,
        knownSecureKeysForIntake,
        knownSecurePrefixesForIntake;
import '../../../services/file_storage.dart';
import '../../../services/local_db_service.dart';
import '../../../services/local_owner/direct_kakao_owner.dart';
import '../../../services/transfer_owner_facts.dart';
import '../../reconfirmation/reconfirmation_execution.dart';
import 'd370_alias_evidence.dart';
import 'creation_activation.dart' show NeverBoundLedgerBinding;
import '../../../services/sqlite_connection.dart';
import '../../../services/sync_operation_admission.dart' show AccountChangeGuard;
import '../../client_notice.dart';
import '../../../services/standalone_auth_service.dart';
import '../../auth/auth_commit_fence.dart';
import '../../auth/pending_account_change.dart';
import '../../auth/same_account_resolution.dart';
import '../../auth/official_account_change_completion.dart';
import '../../creation_scope_record.dart';
import '../../consent_history.dart';
import '../../community_store.dart' show CommunityCreationReceipt, CommunityStore, communityStoreFileName;
import '../../gate/status_verification.dart';
import '../../gate/community_account_client.dart' show ReconfirmationBinding;
import '../../reconfirmation/reconfirmation_record.dart';
import '../../auth/shared_scope_types.dart' show SharedSessionKind;
import '../../auth/shared_scope_assessment.dart' show hasPendingSharedAccountChange;
import '../../sharing/first_share_confirmation.dart';
import '../../sharing/sharing_assembly.dart' show readStoredRevocationRevision;
import '../../sharing/sharing_status.dart' show LocalCaptureOrigin;
import '../../ownership/common_status.dart' show initialOwnershipCacheKeys;
import '../../upload/share_upload_service.dart' show ShareUploadScope;
import '../../v3/normal_observation.dart' show normalContributor;
import '../../capture/capture_retry_store.dart';
import '../../gate/gate_state.dart' show datasetKeyForOfficialId;
import '../../diagnostics/runtime_diagnostics.dart';
import 'control_recovery_types.dart';
import 'control_v2_codec.dart';
import 'legacy_adoption.dart';
import 'legacy_producer_inventory.dart';
import 'legacy_adoption_gateway.dart' show OwnerLegacyIntakeSource;
import 'legacy_owner_scope.dart';

part 'legacy_reconfirmation_intake.dart';
part 'legacy_pending_account_change.dart';

/// 서브소스 판독 실패의 파일-내부 구분: 표 소실은 malformed, 그 밖은 unreadable.
/// 호출 경계에서 계약 상태로 한 번만 매핑한다(종류 뭉개기 0).

/// `OwnerLegacyIntakeSource` 포트(통합 902f9bfd)의 OWNER 구현.
bool _knownAdoptionMeta(String key) =>
    knownCommunityMetaKeysForIntake.contains(key) ||
    knownCommunityMetaPrefixesForIntake.any(key.startsWith) ||
    key.startsWith('ownership_upload:');

final class OwnerLegacyIntakeReader implements OwnerLegacyIntakeSource {
  const OwnerLegacyIntakeReader({
    this.personalDbPath,
    this.documentsDir,
    this.accountRecoveryRoot,
    this.androidOwnerForTest,
    this.authConfig,
    this.reconfirmation,
  });

  /// 시험용 명시 경로(인자 주입). 없으면 제품 경로를 쓴다.
  final String? personalDbPath;
  final String? documentsDir;
  final Directory? accountRecoveryRoot;
  @visibleForTesting
  final Future<bool> Function()? androidOwnerForTest;
  final CommunityAuthConfig? authConfig;
  final ReconfirmationExecution? reconfirmation;

  /// [logicalStore](community.db 경로)의 입양 전 원 상태를 읽는다.
  /// Read the existing personal owner and rule out in-flight file exchanges.
  Future<bool> isCompletedReapprovalPersonalScope(
    String personal, String shared, String member,
  ) async {
    const absent = RecoveryIntakeReadStatus.absent;
    final local = await _readPersonal(personal, strictRestartAbsent: true);
    final personalFiles = await _readFiles(personal);
    final sharedFiles = await _readFiles(shared);
    return local.identity != null && local.member == member &&
        local.phase == absent && local.restart == absent &&
        local.pending == absent && local.datasetExchange == absent &&
        personalFiles.exchange == absent && sharedFiles.exchange == absent;
  }

  @override
  Future<OwnerLegacyIntake> read(
    String logicalStore, {
    bool forLoginBinding = false,
  }) async {
    // prefs를 먼저 읽는다: meta.access denial pair가 community meta와
    // prefs revision을 함께 보기 때문이다(순서를 코드로 고정 — 호출 순서에
    // 기대지 않음).
    final provider = CommunityAuthService.configuredProvider;
    final accountRevision = provider?.accountIdentityRevision;
    final credentials = StandaloneAuthService.credentialGeneration;
    final directSequence = DirectKakaoOwner.lastVerifySeq;
    bool current() =>
        identical(provider, CommunityAuthService.configuredProvider) &&
        accountRevision == provider?.accountIdentityRevision &&
        credentials == StandaloneAuthService.credentialGeneration &&
        directSequence == DirectKakaoOwner.lastVerifySeq;
    final checkAndroid =
        androidOwnerForTest == null &&
        (Platform.isAndroid || authConfig != null);
    final oldPersonalPath = personalDbPath ?? await LocalDbService.getDbPath();
    final oldSharedPath = Platform.isAndroid
        ? p.join(await getDatabasesPath(), communityStoreFileName)
        : logicalStore;
    var personalPath = oldPersonalPath;
    var trustedPaths = true;
    if (checkAndroid) {
      try {
        logicalStore = await CreationScopeRecord.canonicalizeOwnerDb(
          logicalStore,
        );
        personalPath = await CreationScopeRecord.canonicalizeOwnerDb(
          oldPersonalPath,
        );
      } catch (_) {
        trustedPaths = false;
      }
    }
    final prefsResult = await _readPrefs();
    final personal = trustedPaths
        ? await _readPersonal(personalPath)
        : const _Personal.unreadable();
    final secure = await _readSecure();
    final files = trustedPaths
        ? await _readFiles(personalPath)
        : const _Files.unreadable();
    final settings = prefsResult.settings;
    final username = settings[AppPrefsKeys.standaloneUsername];
    final dataset = username is String && username.trim().isNotEmpty
        ? datasetKeyForOfficialId(username)
        : null;
    LegacyOwnerLogin? login;
    bool? sameAndroidOwner;
    LegacyOwnerEvidence? ownerEvidence;
    var requiresSession = false;
    Object? directIdentity;
    try {
      if (checkAndroid && !trustedPaths) {
        sameAndroidOwner = false;
      } else if (checkAndroid) {
        final values = secure.values;
        final member = personal.member;
        if (values == null || settings.isEmpty) {
          throw const FormatException('legacy_owner_storage');
        }
        final direct = DirectKakaoOwner.acceptedMarker(values);
        final prefsDirect = settings[DirectKakaoOwner.prefsMemberIdKey];
        if ((prefsDirect != null && !isLegacyKakaoMember(prefsDirect)) ||
            (direct != null &&
                prefsDirect != null &&
                direct.member != prefsDirect) ||
            username != null && username is! String ||
            settings[AppPrefsKeys.communityOwnerQuarantined] == true ||
            DirectKakaoOwner.hasPreparedMarker(values) ||
            files.exchange == RecoveryIntakeReadStatus.unreadable ||
            files.pendingExchange ||
            !isLegacyKakaoMember(member) ||
            CommunityAuthService.pendingLoginBlocksLegacyAdoption(
              values[AppPrefsKeys.communityPendingLogin],
            )) {
          sameAndroidOwner = false;
        } else {
          final directMember = direct?.member ?? prefsDirect;
          requiresSession = directMember == null;
          login = LegacyOwnerLogin.read(
            values[CommunityAuthService.sessionKey],
            authConfig ??
                CommunityAuthService.configuredProvider?.config ??
                CommunityAuthConfig.fromEnvironment,
          );
          directIdentity = [direct?.member, direct?.nonce, prefsDirect];
          sameAndroidOwner = requiresSession
              ? login != null && login.member == member && dataset != null
              : directMember == member &&
                    (login == null || login.member == member);
        }
      }
    } on FormatException {
      sameAndroidOwner = false;
    }
    final approved = reconfirmation;
    ReconfirmationLocalSnapshot? checked;
    ReconfirmationProgress? progress;
    if (approved != null) {
      if (approved.shared != logicalStore || approved.personal != personalPath) {
        throw const AuthFenceWait('reconfirmation_changed');
      }
      progress = await approved.progress();
      if (forLoginBinding && !progress.activated) {
        throw const AuthFenceWait('reconfirmation_changed');
      }
      checked = await approved.validate();
    }
    LegacyOwnerScope? scope;
    SameAccountOwnerProof? checkedSameAccount;
    CompletedOfficialChangeOwnerProof? checkedOfficialChange;
    final verifiedRecords = <String, String>{};
    final community = !trustedPaths
        ? const _Community.unreadable()
        : await _readCommunity(
            logicalStore,
            prefsResult: prefsResult,
            checkedD422: approved != null,
            checkResolution: approved == null && sameAndroidOwner == true &&
                    login != null && dataset != null && personal.identity != null &&
                    personal.phase == RecoveryIntakeReadStatus.absent &&
                    personal.restart == RecoveryIntakeReadStatus.absent &&
                    personal.pending == RecoveryIntakeReadStatus.absent &&
                    personal.datasetExchange == RecoveryIntakeReadStatus.absent &&
                    files.exchange == RecoveryIntakeReadStatus.absent &&
                    !files.pendingExchange
                ? (db, identity) async {
                    final store = CommunityStore.attached(
                      db is Transaction ? db.database : db as Database,
                    );
                    final raw = await store.meta(sameAccountResolutionKey, db);
                    final actual = await store.meta(officialAccountChangeCompletionKey, db);
                    if (actual != null) {
                      final progress = OfficialAccountChangeCompletion.parse(actual);
                      final checked = await progress.checkBeforeBinding(
                        login: login!, dataset: dataset, shared: logicalStore,
                        personal: personalPath, personalIdentity: personal.identity!,
                        sharedIdentity: identity,
                      );
                      if (checked != null && await checked.matchesIn(db)) {
                        checkedOfficialChange = checked;
                        verifiedRecords[officialAccountChangeCompletionKey] = actual;
                        if (raw != null && await SameAccountResolution.parse(raw).verify()) {
                          verifiedRecords[sameAccountResolutionKey] = raw;
                        }
                        return verifiedRecords;
                      }
                    }
                    if (raw == null) return const {};
                    final receipt = SameAccountResolution.parse(raw);
                    final checked = await receipt.checkBeforeBinding(
                      login: login!, currentDataset: dataset,
                      shared: logicalStore, personal: personalPath,
                      personalIdentity: personal.identity!, sharedIdentity: identity,
                    );
                    if (checked == null || !await checked.matchesIn(db)) {
                      return const {};
                    }
                    checkedSameAccount = checked;
                    verifiedRecords[sameAccountResolutionKey] = raw;
                    return verifiedRecords;
                  }
                : null,
            readScope: sameAndroidOwner == true
                ? (db) async {
                    if (approved != null) {
                      await approved.checkSql(db, checked!, progress!);
                    }
                    scope = await readLegacyOwnerScope(
                      db,
                      login: login,
                      dataset: dataset,
                      requirePositive: requiresSession || forLoginBinding || checkedSameAccount != null || checkedOfficialChange != null,
                      bindLegacyLogin: forLoginBinding,
                      checkedReconfirmation: approved?.record,
                      checkedSameAccountResolution: checkedSameAccount,
                      checkedOfficialChange: checkedOfficialChange,
                    );
                  }
                : null,
          );
    final scopedRecovery = approved != null || checkedSameAccount != null ||
        checkedOfficialChange != null;
    if (sameAndroidOwner == true) {
      final observed = scope;
      final personalIdentity = personal.identity;
      final sharedIdentity = community.identity;
      if (!current() ||
          observed == null ||
          personalIdentity == null ||
          sharedIdentity == null) {
        sameAndroidOwner = false;
      } else {
        const generationKeys = [
          'native_config_generation',
          AppPrefsKeys.officialSessionEpoch,
          DirectKakaoOwner.prefsOwnerRevisionKey,
          AppPrefsKeys.sharingSelected,
          AppPrefsKeys.communityOwnerQuarantined,
        ];
        List<Object?> inputs(String shared, String personalDb) => [
          shared,
          sharedIdentity,
          personalDb,
          personalIdentity,
          requiresSession,
          personal.member,
          directIdentity,
          login?.identity,
          dataset,
          _scopeValues(observed),
          personal.phase.name,
          personal.restart.name,
          personal.pending.name,
          files.exchange.name,
          files.pendingExchange,
          for (final key in generationKeys) settings[key],
        ];
        final digest = approved?.record.ownerDigest ??
            checkedSameAccount?.resolution.sealDigest ??
            checkedOfficialChange?.completion.digest ?? legacyOwnerScopeDigest([
          'canonical-owner-paths-v2',
          ...inputs(logicalStore, personalPath),
        ]);
        // The two old call sites used either the original store spelling or
        // the canonical shared spelling. Both fetched personal via the OS.
        final oldPairs = {
          (oldSharedPath, oldPersonalPath),
          (logicalStore, oldPersonalPath),
          (logicalStore, personalPath),
        };
        final oldPathDigests = [
          for (final (shared, personalDb) in oldPairs)
            legacyOwnerScopeDigest(inputs(shared, personalDb)),
        ];
        ownerEvidence = LegacyOwnerEvidence(
          digest: digest,
          personalRole: p.basename(personalPath),
          oldPathDigests: scopedRecovery ? const [] : List.unmodifiable(oldPathDigests),
          usesSession: requiresSession,
          protect: <T>(Future<T> Function() body) => AuthSessionWriterLatch()
              .run(() => LocalDbService.withStorageExchange(personalPath, body)),
          reread: () async {
            if (!current()) return null;
            final next = await read(
              logicalStore,
              forLoginBinding: forLoginBinding,
            );
            final reads = scopedRecovery ? next.d370Reads : next.adoptionReads;
            if (!current() ||
                reads['personalAccountChangePhase'] !=
                    RecoveryIntakeReadStatus.absent ||
                reads['personalAccountChangePending'] !=
                    RecoveryIntakeReadStatus.absent ||
                reads.values.any(
                  (value) =>
                      value == RecoveryIntakeReadStatus.unreadable ||
                      value == RecoveryIntakeReadStatus.malformed,
                )) {
              return null;
            }
            return next.ownerEvidence;
          },
          checkSql: (db) async {
            await _recheckRetainedWriters(
              db, verifiedRecovery: verifiedRecords, checkedD422: approved != null,
            );
            if (approved != null) {
              await approved.checkSql(db, checked!, await approved.progress());
            }
            if (!current() ||
                await DatabaseFiles.identity(File(logicalStore)) !=
                    sharedIdentity ||
                await DatabaseFiles.identity(File(personalPath)) !=
                    personalIdentity ||
                legacyOwnerScopeDigest(
                      _scopeValues(
                        await readLegacyOwnerScope(
                          db,
                          login: login,
                          dataset: dataset,
                          requirePositive: requiresSession || forLoginBinding || checkedSameAccount != null || checkedOfficialChange != null,
                          bindLegacyLogin: forLoginBinding,
                          checkedReconfirmation: approved?.record,
                      checkedSameAccountResolution: checkedSameAccount,
                      checkedOfficialChange: checkedOfficialChange,
                        ),
                      ),
                    ) !=
                    legacyOwnerScopeDigest(_scopeValues(observed))) {
              throw const FormatException('legacy_owner_scope_changed');
            }
          },
        );
      }
    }

    RecoveryIntakeReadStatus combine(List<RecoveryIntakeReadStatus> parts) {
      if (parts.contains(RecoveryIntakeReadStatus.malformed)) {
        return RecoveryIntakeReadStatus.malformed;
      }
      if (parts.contains(RecoveryIntakeReadStatus.unreadable)) {
        return RecoveryIntakeReadStatus.unreadable;
      }
      if (parts.contains(RecoveryIntakeReadStatus.present)) {
        return RecoveryIntakeReadStatus.present;
      }
      return RecoveryIntakeReadStatus.absent;
    }

    final producer = community.producerInventory;
    Map<String, RecoveryIntakeReadStatus> buildReads({
      required bool includeProducers,
      bool forD370 = false,
    }) => <String, RecoveryIntakeReadStatus>{
      'canonicalUuid': community.uuid,
      'personalAccountChangePhase': combine([personal.phase, personal.restart]),
      'personalAccountChangePending': combine([
        personal.pending,
        if (!(forD370 && scopedRecovery && ownerEvidence != null &&
            community.sharedChange == RecoveryIntakeReadStatus.present))
          community.sharedChange,
        producer.writers.pending,
      ]),
      'sharedJournal': combine([
        ...community.journalTables,
        producer.writers.journal,
        community.captureProcessing,
        files.captureRetry,
        if (includeProducers) producer.sharedJournal,
      ]),
      'sharedReceipt': combine([
        ...community.receiptTables,
        community.metaReceipts,
        producer.writers.receipt,
      ]),
      'sharedContext': combine([community.context, secure.connection]),
      'sharedAuthAuthority': combine([
        community.authority,
        community.preparation,
      ]),
      'sharedAccessEvidence': combine([
        ...secure.accessEvidence,
        prefsResult.sharedAccess,
        community.metaAccess,
        producer.writers.access,
        community.metaProgress,
        if (includeProducers) producer.sharedAccessEvidence,
      ]),
      'exchangeHistory': combine([
        files.exchange,
        community.datasetExchange,
        personal.datasetExchange,
      ]),
      'recoveryHistory': combine([
        if (includeProducers) producer.recoveryHistory else community.leases,
        ...community.recoveryTables,
        producer.writers.recovery,
        producer.writers.neutral,
        if (includeProducers) producer.unclassified else community.unclassified,
        secure.unknownSecure,
      ]),
    };
    final reads = buildReads(includeProducers: false);
    if (androidOwnerForTest case final readOwner?) {
      try {
        sameAndroidOwner = await readOwner();
      } catch (_) {
        reads['personalAccountChangePending'] =
            RecoveryIntakeReadStatus.unreadable;
      }
    }
    final sameOwnerReads = sameAndroidOwner == true
        ? buildReads(includeProducers: true, forD370: scopedRecovery)
        : null;
    final adoptionReads = scopedRecovery ? reads : sameOwnerReads ?? reads;
    if (adoptionReads['recoveryHistory'] == RecoveryIntakeReadStatus.malformed) {
      if (sameOwnerReads == null &&
          community.leases == RecoveryIntakeReadStatus.malformed &&
          producer.recoveryHistory == RecoveryIntakeReadStatus.present &&
          producer.unclassified == RecoveryIntakeReadStatus.absent) {
        RuntimeDiagnostics.legacyRecoveryHistoryMalformed(
          LegacyRecoveryHistoryInput.ownerUnverified,
        );
      }
      for (final source in community.malformedRecovery) {
        RuntimeDiagnostics.legacyRecoveryHistoryMalformed(source);
      }
      if (secure.unknownSecure == RecoveryIntakeReadStatus.malformed) {
        RuntimeDiagnostics.legacyRecoveryHistoryMalformed(
          LegacyRecoveryHistoryInput.secureInventory,
        );
      }
    }
    return OwnerLegacyIntake(
      reads: reads,
      sameAndroidOwner: sameAndroidOwner,
      sameOwnerReads: sameOwnerReads,
      ownerEvidence: ownerEvidence,
      reconfirmationOnly: scopedRecovery,
      producerInventory: community.producerInventory,
      incarnation: community.uuid == RecoveryIntakeReadStatus.present
          ? community.incarnation
          : null,
    );
  }

  static List<Object?> _scopeValues(LegacyOwnerScope scope) => [
    scope.local,
    scope.positive,
    scope.fingerprint,
    scope.dataset,
    scope.project,
    scope.workGeneration,
    scope.sourceGeneration,
    scope.authority,
  ];

  // sqflite skips BEGIN/COMMIT for its readOnly transaction mode. Keep the
  // snapshot explicit on the same coordinated handle.
  static Future<T> _readSnapshot<T>(
    Database db,
    Future<T> Function(DatabaseExecutor) body,
  ) => db.transaction((tx) async {
    await tx.execute('BEGIN DEFERRED');
    try {
      return await body(tx);
    } finally {
      await tx.execute('ROLLBACK');
    }
  });

  // -- community.db ---------------------------------------------------------

  Future<_Community> _readCommunity(
    String logicalStore, {
    required _Prefs prefsResult,
    bool checkedD422 = false,
    Future<void> Function(DatabaseExecutor)? readScope,
    Future<Map<String, String>> Function(DatabaseExecutor, String)? checkResolution,
  }) async {
    try {
      if (!await File(logicalStore).exists()) {
        return const _Community.unreadable();
      }
    } catch (_) {
      return const _Community.unreadable();
    }
    late final Database db;
    try {
      db = await openAppDatabase(
        logicalStore,
        readOnly: true,
        singleInstance: false,
      );
    } catch (_) {
      return const _Community.unreadable();
    }
    try {
      final identity = await DatabaseFiles.identity(File(logicalStore));
      return await _readSnapshot(db, (tx) async {
        final data = await _readCommunityDb(
          tx,
          prefsResult: prefsResult,
          identity: identity,
          checkedD422: checkedD422,
          verifiedRecovery: await checkResolution?.call(tx, identity) ?? const {},
        );
        try {
          await readScope?.call(tx);
        } on FormatException {
          // Intact legacy rows may still be ineligible as owner evidence.
        }
        if (await DatabaseFiles.identity(File(logicalStore)) != identity) {
          return const _Community.unreadable();
        }
        return data;
      });
    } catch (_) {
      return const _Community.unreadable();
    } finally {
      await db.close();
    }
  }

  Future<_Community> _readCommunityDb(
    DatabaseExecutor db, {
    required _Prefs prefsResult,
    required String identity,
    bool checkedD422 = false,
    Map<String, String> verifiedRecovery = const {},
  }) async {
    // 메타 전체를 한 번에 읽고 나서 분류한다(열거 후 필터 — 계약 aggregation).
    // P3: 문자열이 아닌 키·값 행은 조용히 버리지 않는다. 값 이상은 그 키의
    // malformed, 키 이상은 분류 불가 잔여(unclassified)다.
    Map<String, String> meta = const {};
    final badMetaValues = <String>{};
    var badMetaKeys = false;
    List<String> tables = const [];
    try {
      final rows = await db.rawQuery('SELECT key, value FROM meta');
      final m = <String, String>{};
      for (final r in rows) {
        final k = r['key'];
        final v = r['value'];
        if (k is! String) {
          badMetaKeys = true;
          continue;
        }
        if (v is! String) {
          badMetaValues.add(k);
          continue;
        }
        m[k] = v;
      }
      meta = m;
      final trows = await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'",
      );
      tables = [for (final r in trows) r['name'] as String];
    } catch (_) {
      // meta 표 자체가 없거나 읽히지 않으면 community 판독 전체가 불가하다.
      return const _Community.unreadable();
    }

    // canonicalUuid: meta.db_incarnation.
    RecoveryIntakeReadStatus uuid = RecoveryIntakeReadStatus.absent;
    String? incarnation;
    final rawIncarnation = meta['db_incarnation'];
    if (badMetaValues.contains('db_incarnation')) {
      uuid = RecoveryIntakeReadStatus.malformed;
    } else if (rawIncarnation != null) {
      if (rawIncarnation.isEmpty) {
        uuid = RecoveryIntakeReadStatus.malformed;
      } else {
        try {
          ControlV2Contract.instance.validate('uuid', rawIncarnation);
          uuid = RecoveryIntakeReadStatus.present;
          incarnation = rawIncarnation;
        } catch (_) {
          uuid = RecoveryIntakeReadStatus.malformed;
        }
      }
    }

    // SQL 행 존재 검사. base표 소실은 malformed, lazy표 부재는 absent.
    Future<RecoveryIntakeReadStatus> rows(
      String table, {
      required bool base,
    }) async {
      try {
        final hit = await db.rawQuery('SELECT 1 FROM $table LIMIT 1');
        return hit.isEmpty
            ? RecoveryIntakeReadStatus.absent
            : RecoveryIntakeReadStatus.present;
      } catch (e) {
        return classifyIntakeTableReadError(e, base: base);
      }
    }

    const baseJournal = [
      'source_journal',
      'outbox',
      'report_latest',
      'report_latest_staging',
      'detail_status',
      'upload_runs',
      'schedule_runs',
      'rebuild_jobs',
      'rebuild_items',
      'upload_control',
    ];
    final journalTables = <RecoveryIntakeReadStatus>[];
    for (final t in baseJournal) {
      journalTables.add(await rows(t, base: true));
    }
    const lazyJournal = [
      'raw_backfill_items',
      'raw_backfill_supplements',
      'raw_body_blobs',
      'v3_source_queue',
      'v3_source_cursor',
      'legacy_outbox_disposition',
      'legacy_outbox_handoff',
      'legacy_outbox_handoff_items',
      'legacy_outbox_deferred_scan',
      'legacy_outbox_scan',
    ];
    for (final t in lazyJournal) {
      journalTables.add(await rows(t, base: false));
    }
    journalTables.add(await _v3KeyGroup(db, _v3BatchPrefixes));

    final receiptTables = <RecoveryIntakeReadStatus>[
      await rows('legacy_outbox_history', base: false),
      await rows('legacy_outbox_resolution', base: false),
      await _v3KeyGroup(db, _v3AckPrefixes),
    ];

    // meta 키군: 정확한 키 + 접두사. 행 있음 → 값 비어 있으면 malformed.
    RecoveryIntakeReadStatus metaHit(String key, {bool emptyMalformed = true}) {
      if (badMetaValues.contains(key)) {
        return RecoveryIntakeReadStatus.malformed;
      }
      if (!meta.containsKey(key)) return RecoveryIntakeReadStatus.absent;
      final v = meta[key]!;
      if (v.isEmpty && emptyMalformed) {
        return RecoveryIntakeReadStatus.malformed;
      }
      return RecoveryIntakeReadStatus.present;
    }

    RecoveryIntakeReadStatus metaPrefixHit(String prefix) {
      for (final k in badMetaValues) {
        if (k.startsWith(prefix)) return RecoveryIntakeReadStatus.malformed;
      }
      var saw = false;
      for (final e in meta.entries) {
        if (!e.key.startsWith(prefix)) continue;
        saw = true;
        if (e.value.isEmpty) return RecoveryIntakeReadStatus.malformed;
      }
      return saw
          ? RecoveryIntakeReadStatus.present
          : RecoveryIntakeReadStatus.absent;
    }

    RecoveryIntakeReadStatus aggregateHits(
      List<RecoveryIntakeReadStatus> parts,
    ) {
      if (parts.contains(RecoveryIntakeReadStatus.malformed)) {
        return RecoveryIntakeReadStatus.malformed;
      }
      if (parts.contains(RecoveryIntakeReadStatus.unreadable)) {
        return RecoveryIntakeReadStatus.unreadable;
      }
      if (parts.contains(RecoveryIntakeReadStatus.present)) {
        return RecoveryIntakeReadStatus.present;
      }
      return RecoveryIntakeReadStatus.absent;
    }

    // sql.context: 행 0 = Q1 trace. 중립은 id=1 단일 비활성+신원 전부 NULL+
    // 이유 ∈ {mode_unselected, demo_mode, gate:kakao_required}만.
    final context = await _readContext(db);

    // meta.shared_change.
    RecoveryIntakeReadStatus sharedChange;
    if (badMetaValues.contains('official_account_change_shared_scope_v1')) {
      sharedChange = RecoveryIntakeReadStatus.malformed;
    } else if (!meta.containsKey('official_account_change_shared_scope_v1')) {
      sharedChange = RecoveryIntakeReadStatus.absent;
    } else {
      final raw = meta['official_account_change_shared_scope_v1']!;
      if (raw.isEmpty) {
        sharedChange = RecoveryIntakeReadStatus.malformed;
      } else {
        try {
          sharedChange = jsonDecode(raw) is Map
              ? RecoveryIntakeReadStatus.present
              : RecoveryIntakeReadStatus.malformed;
        } catch (_) {
          sharedChange = RecoveryIntakeReadStatus.malformed;
        }
      }
    }

    // meta.access 6키 + D252 ownership_upload trio(NOT_RUN → present면 흔적).
    // prefs revision은 호출자가 함께 넘긴다(읽기 순서 의존 0).
    // 비문자열 값 키 집합도 함께 받아 그 키는 malformed로 올린다(P3).
    final metaAccess = _combineMetaAccess(meta, prefsResult, badMetaValues);

    // meta.progress 4키.
    final metaProgress = aggregateHits([
      metaHit('progress_report.last'),
      metaHit('progress_report.maintenance'),
      metaHit('progress_report.result'),
      metaHit('client_notice'),
    ]);

    // meta.capture_processing 키군(ingest_status 포함 — never-bound NOT_RUN).
    final captureProcessing = aggregateHits([
      for (final k in _captureProcessingKeys) metaHit(k),
      for (final p in _captureProcessingPrefixes) metaPrefixHit(p),
    ]);

    // meta.receipts: raw_receipt:*, deletion_pending:*.
    final metaReceipts = aggregateHits([
      metaPrefixHit('raw_receipt:'),
      metaPrefixHit('deletion_pending:'),
    ]);

    // meta.dataset_exchange: dataset_history/next_revision(+community-meta
    // pc_import_current:* — 같은 계열이므로 dataset 교환으로 본다).
    RecoveryIntakeReadStatus historyPart =
        badMetaValues.contains('dataset_history')
        ? RecoveryIntakeReadStatus.malformed
        : _datasetHistory(meta['dataset_history']);
    RecoveryIntakeReadStatus revisionPart =
        badMetaValues.contains('next_revision')
        ? RecoveryIntakeReadStatus.malformed
        : _nextRevision(meta['next_revision']);
    final datasetExchange = aggregateHits([
      historyPart,
      revisionPart,
      metaPrefixHit('pc_import_current:'),
    ]);

    // sql.shared_leases.
    final leaseRows = await readLegacyProducerLeases(db);
    final leases = await _readLeases(db, leaseRows);
    final malformedRecovery = <LegacyRecoveryHistoryInput>{};
    final producerInventory = await readLegacyProducerRows(
      db,
      meta: {...meta, for (final key in badMetaValues) key: null},
      leases: leaseRows,
      tables: tables,
      knownMeta: (key) => _knownAdoptionMeta(key) ||
          (checkedD422 && _knownD422StatusMeta(key, meta[key])) ||
          (verifiedRecovery.containsKey(key) && verifiedRecovery[key] == meta[key]),
      knownLease: (key) => _isPersonalLease(key) || _isSharedLease(key),
      onMalformedRecovery: malformedRecovery.add,
    );

    // sql.retired_campaign(lazy 5표).
    final recoveryTables = <RecoveryIntakeReadStatus>[];
    for (final t in [
      'campaign_runs',
      'campaign_attempts',
      'campaign_attempt_items',
      'campaign_attempt_source',
      'campaign_reconcile_rec',
    ]) {
      recoveryTables.add(await rows(t, base: false));
    }
    recoveryTables.add(await _v3Remaining(db));
    if (tables.any(legacyMigrationStagingTables.contains)) {
      recoveryTables.add(RecoveryIntakeReadStatus.malformed);
      malformedRecovery.add(LegacyRecoveryHistoryInput.migrationTable);
    }

    // inventory.unclassified: 알려지지 않은 표·meta 키는 reject.
    // secure 잔여는 _readSecure에서 함께 본다.
    final unknownTables = [
      for (final t in tables)
        if (t != 'android_metadata' &&
            !knownCommunityTablesForIntake.contains(t))
          t,
    ];
    final unknownMeta = [
      for (final k in meta.keys)
        if (!_knownAdoptionMeta(k) &&
            !isClassifiedLegacyWriterMeta(k) &&
            !(checkedD422 && _knownD422StatusMeta(k, meta[k])))
          k,
    ];
    final unclassified =
        (unknownTables.isNotEmpty || unknownMeta.isNotEmpty || badMetaKeys)
        ? RecoveryIntakeReadStatus.malformed
        : RecoveryIntakeReadStatus.absent;
    if (unknownTables.isNotEmpty) {
      malformedRecovery.add(LegacyRecoveryHistoryInput.communityTable);
    }
    if (unknownMeta.isNotEmpty || badMetaKeys) {
      malformedRecovery.add(LegacyRecoveryHistoryInput.communityMeta);
    }

    // sql.auth_authority / auth_transition_preparation: 표 없으면 virgin absent.
    RecoveryIntakeReadStatus authority = RecoveryIntakeReadStatus.absent;
    RecoveryIntakeReadStatus preparation = RecoveryIntakeReadStatus.absent;
    try {
      final arows = await db.rawQuery('SELECT 1 FROM auth_authority LIMIT 1');
      authority = arows.isEmpty
          ? RecoveryIntakeReadStatus.absent
          : RecoveryIntakeReadStatus.present;
    } catch (e) {
      authority = classifyIntakeTableReadError(e, base: false);
    }
    try {
      final prows = await db.rawQuery(
        'SELECT 1 FROM auth_transition_preparation LIMIT 1',
      );
      preparation = prows.isEmpty
          ? RecoveryIntakeReadStatus.absent
          : RecoveryIntakeReadStatus.present;
    } catch (e) {
      preparation = classifyIntakeTableReadError(e, base: false);
    }

    return _Community(
      identity: identity,
      producerInventory: (
        writers: producerInventory.writers,
        sharedJournal: producerInventory.sharedJournal,
        sharedAccessEvidence: producerInventory.sharedAccessEvidence,
        recoveryHistory: aggregateHits([
          producerInventory.recoveryHistory,
          if (leases == RecoveryIntakeReadStatus.unreadable) leases,
          if (leaseRows?.any((row) {
                final name = row['name'];
                return name is String && _isSharedLease(name);
              }) ??
              false)
            RecoveryIntakeReadStatus.present,
        ]),
        unclassified: badMetaKeys || unknownTables.isNotEmpty
            ? RecoveryIntakeReadStatus.malformed
            : producerInventory.unclassified,
      ),
      uuid: uuid,
      incarnation: incarnation,
      journalTables: journalTables,
      receiptTables: receiptTables,
      captureProcessing: captureProcessing,
      metaReceipts: metaReceipts,
      context: context,
      sharedChange: sharedChange,
      authority: authority,
      preparation: preparation,
      metaAccess: metaAccess,
      metaProgress: metaProgress,
      datasetExchange: datasetExchange,
      leases: leases,
      recoveryTables: recoveryTables,
      unclassified: unclassified,
      malformedRecovery: malformedRecovery,
    );
  }

  // Re-read damaged values and pending obligations inside the guarded SQL
  // transaction too. Prior catalog replay compares only the original read set.
  Future<void> _recheckRetainedWriters(
    DatabaseExecutor db, {
    Map<String, String> verifiedRecovery = const {},
    bool checkedD422 = false,
  }) async {
    final meta = {
      for (final row in await db.query('meta', columns: ['key', 'value']))
        row['key'] as String: row['value'],
    };
    final tables = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type='table'",
    );
    final names = [for (final row in tables) row['name'] as String];
    if (names.any(legacyMigrationStagingTables.contains) ||
        names.any((name) => name != 'android_metadata' &&
            !name.startsWith('sqlite_') &&
            !knownCommunityTablesForIntake.contains(name))) {
      throw const FormatException('legacy_writer_catalog_changed');
    }
    final inventory = await readLegacyProducerRows(
      db,
      meta: meta,
      tables: names,
      knownMeta: (key) => _knownAdoptionMeta(key) ||
          (checkedD422 && _knownD422StatusMeta(key, meta[key])) ||
          (verifiedRecovery.containsKey(key) && verifiedRecovery[key] == meta[key]),
      leases: await readLegacyProducerLeases(db),
      knownLease: (key) => _isPersonalLease(key) || _isSharedLease(key),
    );
    final rows = inventory.writers;
    final history = combineLegacyReads([
      rows.journal,
      rows.receipt,
      rows.access,
      rows.recovery,
      rows.neutral,
      inventory.sharedJournal,
      inventory.sharedAccessEvidence,
      inventory.recoveryHistory,
      inventory.unclassified,
    ]);
    if (rows.pending != RecoveryIntakeReadStatus.absent ||
        history == RecoveryIntakeReadStatus.malformed ||
        history == RecoveryIntakeReadStatus.unreadable) {
      throw const FormatException('legacy_writer_evidence_changed');
    }
  }

  Future<RecoveryIntakeReadStatus> _readContext(DatabaseExecutor db) async {
    List<Map<String, Object?>> rows;
    try {
      rows = await db.rawQuery('SELECT * FROM context');
    } catch (e) {
      // base표 소실은 required-loss → malformed, 그 밖은 unreadable.
      return classifyIntakeTableReadError(e, base: true);
    }
    // Q1: 행 자체가 없으면 철회 신호 → 흔적. virgin absent가 아니다.
    if (rows.isEmpty) return RecoveryIntakeReadStatus.present;
    if (rows.length != 1) return RecoveryIntakeReadStatus.present;
    return classifyLegacyContextRow(rows.single);
  }

  RecoveryIntakeReadStatus _combineMetaAccess(
    Map<String, String> meta,
    _Prefs prefs,
    Set<String> badMetaValues,
  ) {
    final parts = <RecoveryIntakeReadStatus>[];
    final denial = meta['access_explicit_denial_v1'];
    final mrevRaw = meta['access_denial_revision_v1'];
    int? asInt(String v) => int.tryParse(v);
    // prefs 전체 읽기 실패는 revision 서브소스 실패다(없음으로 내리지 않음).
    final prefsFailed =
        prefs.sharedAccess == RecoveryIntakeReadStatus.unreadable;

    // P3: 비문자열 값 키는 그 키의 malformed다.
    for (final k in [
      'access_explicit_denial_v1',
      'access_denial_revision_v1',
      'revoke_pending',
      'work_generation',
      'source_generation',
      'sharing_capture_origin_v1',
    ]) {
      if (badMetaValues.contains(k)) {
        parts.add(RecoveryIntakeReadStatus.malformed);
      }
    }
    for (final k in badMetaValues) {
      if (k.startsWith('ownership_upload:')) {
        parts.add(RecoveryIntakeReadStatus.malformed);
        break;
      }
    }

    // P1: 아래 4키(revoke·세대 2·귀속 원점)는 denial 유무와 무관하게 항상
    // 실제로 읽는다. 중립 pair가 있어도 건너뛰지 않는다(건너뛰면 흔적 승인).
    parts.add(
      meta.containsKey('revoke_pending')
          ? (meta['revoke_pending']!.isEmpty
                ? RecoveryIntakeReadStatus.malformed
                : RecoveryIntakeReadStatus.present)
          : RecoveryIntakeReadStatus.absent,
    );
    for (final k in ['work_generation', 'source_generation']) {
      parts.add(_generationPart(meta[k], zeroNeutral: true, absentOk: true));
    }
    parts.add(
      meta.containsKey('sharing_capture_origin_v1')
          ? (meta['sharing_capture_origin_v1']!.isEmpty
                ? RecoveryIntakeReadStatus.malformed
                : RecoveryIntakeReadStatus.present)
          : RecoveryIntakeReadStatus.absent,
    );

    if (denial == null) {
      // denial 없음: revision 단독 서브소스
      // (없음·0=absent, 양수·UUID=present, 음수·파손=malformed).
      parts.add(_generationPart(mrevRaw, zeroNeutral: true, absentOk: true));
      if (prefsFailed) {
        parts.add(RecoveryIntakeReadStatus.unreadable);
      } else if (prefs.revisionBad) {
        parts.add(RecoveryIntakeReadStatus.malformed);
      } else if (prefs.revision == null) {
        // UUID 모양 revision: 단독으로도 흔적.
        parts.add(RecoveryIntakeReadStatus.present);
      } else if (prefs.revision != 0) {
        parts.add(
          prefs.revision! > 0
              ? RecoveryIntakeReadStatus.present
              : RecoveryIntakeReadStatus.malformed,
        );
      }
    } else {
      // denial 있음: D250 pair가 맞아야 중립, 아니면 흔적. prefs를 읽지
      // 못했으면 pair를 증명할 수 없으므로 unreadable, 파손된 값은 malformed다.
      if (prefsFailed) {
        parts.add(RecoveryIntakeReadStatus.unreadable);
      } else if (prefs.revisionBad) {
        parts.add(RecoveryIntakeReadStatus.malformed);
      } else {
        final mrev = mrevRaw == null ? null : asInt(mrevRaw);
        final neutral =
            denial == 'kakao_required' &&
            mrev != null &&
            mrev >= 1 &&
            prefs.revision == mrev;
        parts.add(
          neutral
              ? RecoveryIntakeReadStatus.absent
              : RecoveryIntakeReadStatus.present,
        );
        if (mrevRaw != null && mrev == null) {
          parts.add(
            _isUuidShape(mrevRaw)
                ? RecoveryIntakeReadStatus.present
                : RecoveryIntakeReadStatus.malformed,
          );
        }
      }
      if (denial.isEmpty) {
        parts.add(RecoveryIntakeReadStatus.malformed);
      }
    }
    // D252 ownership_upload trio: never-bound NOT_RUN → 있으면 흔적.
    for (final k in meta.keys) {
      if (k.startsWith('ownership_upload:')) {
        parts.add(RecoveryIntakeReadStatus.present);
        break;
      }
    }
    if (parts.contains(RecoveryIntakeReadStatus.malformed)) {
      return RecoveryIntakeReadStatus.malformed;
    }
    if (parts.contains(RecoveryIntakeReadStatus.unreadable)) {
      return RecoveryIntakeReadStatus.unreadable;
    }
    if (parts.contains(RecoveryIntakeReadStatus.present)) {
      return RecoveryIntakeReadStatus.present;
    }
    return RecoveryIntakeReadStatus.absent;
  }

  RecoveryIntakeReadStatus _generationPart(
    String? raw, {
    required bool zeroNeutral,
    required bool absentOk,
  }) {
    if (raw == null) {
      return absentOk
          ? RecoveryIntakeReadStatus.absent
          : RecoveryIntakeReadStatus.malformed;
    }
    if (zeroNeutral && raw == '0') return RecoveryIntakeReadStatus.absent;
    final n = int.tryParse(raw);
    if (n == null) {
      return _isUuidShape(raw)
          ? RecoveryIntakeReadStatus.present
          : RecoveryIntakeReadStatus.malformed;
    }
    return n > 0
        ? RecoveryIntakeReadStatus.present
        : RecoveryIntakeReadStatus.absent;
  }

  RecoveryIntakeReadStatus _datasetHistory(String? raw) {
    if (raw == null || raw == '[]') return RecoveryIntakeReadStatus.absent;
    try {
      final decoded = jsonDecode(raw);
      return decoded is List && decoded.isNotEmpty
          ? RecoveryIntakeReadStatus.present
          : RecoveryIntakeReadStatus.malformed;
    } catch (_) {
      return RecoveryIntakeReadStatus.malformed;
    }
  }

  RecoveryIntakeReadStatus _nextRevision(String? raw) {
    if (raw == null || raw == '1') return RecoveryIntakeReadStatus.absent;
    final n = raw.isEmpty ? null : int.tryParse(raw);
    if (n == null) return RecoveryIntakeReadStatus.malformed;
    return n > 1
        ? RecoveryIntakeReadStatus.present
        : RecoveryIntakeReadStatus.absent;
  }

  Future<RecoveryIntakeReadStatus> _readLeases(
    DatabaseExecutor db,
    List<Map<String, Object?>>? rows,
  ) async {
    if (rows == null) {
      try {
        await db.query('leases', columns: ['owner', 'until'], limit: 1);
      } catch (error) {
        return classifyIntakeTableReadError(error, base: true);
      }
      return RecoveryIntakeReadStatus.unreadable;
    }
    if (rows.isEmpty) return RecoveryIntakeReadStatus.absent;
    var shared = 0;
    for (final r in rows) {
      final name = r['name'];
      if (name is! String) return RecoveryIntakeReadStatus.malformed;
      if (name == 'auth_refresh') {
        // Parsed from this same row by the shared writer classifier.
        continue;
      }
      if (_isSharedLease(name)) {
        shared++;
      } else if (!_isPersonalLease(name)) {
        return RecoveryIntakeReadStatus.malformed;
      }
    }
    return shared > 0
        ? RecoveryIntakeReadStatus.present
        : RecoveryIntakeReadStatus.absent;
  }

  Future<RecoveryIntakeReadStatus> _v3KeyGroup(
    DatabaseExecutor db,
    List<String> prefixes,
  ) async {
    try {
      final where = prefixes.map((p) => "key LIKE '$p%'").join(' OR ');
      final hit = await db.rawQuery(
        'SELECT 1 FROM v3_client_state WHERE $where LIMIT 1',
      );
      return hit.isEmpty
          ? RecoveryIntakeReadStatus.absent
          : RecoveryIntakeReadStatus.present;
    } catch (e) {
      return classifyIntakeTableReadError(e, base: false);
    }
  }

  Future<RecoveryIntakeReadStatus> _v3Remaining(DatabaseExecutor db) async {
    const excluded = [..._v3BatchPrefixes, ..._v3AckPrefixes];
    try {
      final where = excluded.map((p) => "key NOT LIKE '$p%'").join(' AND ');
      final hit = await db.rawQuery(
        'SELECT 1 FROM v3_client_state WHERE $where LIMIT 1',
      );
      return hit.isEmpty
          ? RecoveryIntakeReadStatus.absent
          : RecoveryIntakeReadStatus.present;
    } catch (e) {
      return classifyIntakeTableReadError(e, base: false);
    }
  }

  // -- personal DB ----------------------------------------------------------

  Future<_Personal> _readPersonal(
    String path, {
    bool strictRestartAbsent = false,
  }) async {
    try {
      if (!await File(path).exists()) return const _Personal.unreadable();
    } catch (_) {
      return const _Personal.unreadable();
    }
    late final Database db;
    try {
      db = await openAppDatabase(path, readOnly: true, singleInstance: false);
    } catch (_) {
      return const _Personal.unreadable();
    }
    try {
      final identity = await DatabaseFiles.identity(File(path));
      return await _readSnapshot(db, (tx) async {
        Future<RecoveryIntakeReadStatus> item(
          String key, {
          required RecoveryIntakeReadStatus Function(String value) onValue,
        }) async {
          List<Map<String, Object?>> rows;
          try {
            rows = await tx.query(
              'sync_meta',
              columns: ['value'],
              where: 'key = ?',
              whereArgs: [key],
            );
          } catch (e) {
            return classifyIntakeTableReadError(e, base: true);
          }
          if (rows.isEmpty) return RecoveryIntakeReadStatus.absent;
          final v = rows.single['value'];
          if (v is! String) return RecoveryIntakeReadStatus.unreadable;
          if (v.isEmpty) return RecoveryIntakeReadStatus.malformed;
          return onValue(v);
        }

        var completedOfficialPhase = false;
        final phase = await item(
          'official_account_change_phase_v1',
          onValue: (v) {
            try {
              final decoded = jsonDecode(v);
              if (decoded is! Map) return RecoveryIntakeReadStatus.malformed;
              final stage = decoded['stage'];
              if (stage == 'completed') {
                completedOfficialPhase = LocalDbService.isCompletedOfficialChangePhase(v);
              }
              return stage is String && stage.isNotEmpty
                  ? RecoveryIntakeReadStatus.present
                  : RecoveryIntakeReadStatus.malformed;
            } catch (_) {
              return RecoveryIntakeReadStatus.malformed;
            }
          },
        );
        RecoveryIntakeReadStatus restart;
        try {
          final rrows = await tx.query(
            'sync_meta',
            columns: ['value'],
            where: 'key = ?',
            whereArgs: ['official_account_restart_required'],
          );
          if (rrows.isEmpty) {
            restart = RecoveryIntakeReadStatus.absent;
          } else {
            final v = rrows.single['value'];
            if (v is! String) {
              restart = RecoveryIntakeReadStatus.unreadable;
            } else if (v == 'true') {
              restart = RecoveryIntakeReadStatus.present;
            } else if (v == 'false') {
              restart = strictRestartAbsent
                  ? RecoveryIntakeReadStatus.present
                  : RecoveryIntakeReadStatus.absent;
            } else {
              restart = RecoveryIntakeReadStatus.malformed;
            }
          }
        } catch (e) {
          restart = classifyIntakeTableReadError(e, base: true);
        }
        final officialPending = await item(
          'official_account_change_pending',
          onValue: (_) => RecoveryIntakeReadStatus.present,
        );

        final ownerPending = await item(
          LocalDbService.localOwnerChangeCommitKey,
          onValue: (_) => RecoveryIntakeReadStatus.present,
        );
        final memberRows = await tx.query(
          'sync_meta',
          columns: ['value'],
          where: 'key = ?',
          whereArgs: [LocalDbService.kakaoMemberMetaKey],
        );
        final member = memberRows.isEmpty ? null : memberRows.single['value'];
        RecoveryIntakeReadStatus datasetExchange;
        try {
          final pc = await tx.rawQuery(
            "SELECT value FROM sync_meta WHERE key GLOB 'pc_import_current:*'",
          );
          final legacy = await tx.query(
            'sync_meta',
            columns: ['value'],
            where: 'key = ?',
            whereArgs: ['legacy_reset'],
          );
          final parts = <RecoveryIntakeReadStatus>[];
          if (pc.isEmpty) {
            parts.add(RecoveryIntakeReadStatus.absent);
          } else {
            var bad = false;
            for (final r in pc) {
              final v = r['value'];
              if (v is! String || v.isEmpty) bad = true;
            }
            parts.add(
              bad
                  ? RecoveryIntakeReadStatus.malformed
                  : RecoveryIntakeReadStatus.present,
            );
          }
          if (legacy.isEmpty) {
            parts.add(RecoveryIntakeReadStatus.absent);
          } else {
            final raw = legacy.single['value'];
            if (raw is! String || raw.isEmpty) {
              parts.add(RecoveryIntakeReadStatus.malformed);
            } else {
              try {
                jsonDecode(raw);
                parts.add(RecoveryIntakeReadStatus.present);
              } catch (_) {
                parts.add(RecoveryIntakeReadStatus.malformed);
              }
            }
          }
          datasetExchange = parts.contains(RecoveryIntakeReadStatus.malformed)
              ? RecoveryIntakeReadStatus.malformed
              : parts.contains(RecoveryIntakeReadStatus.present)
              ? RecoveryIntakeReadStatus.present
              : RecoveryIntakeReadStatus.absent;
        } catch (e) {
          datasetExchange = classifyIntakeTableReadError(e, base: true);
        }
        if (await DatabaseFiles.identity(File(path)) != identity) {
          return const _Personal.unreadable();
        }
        return _Personal(
          identity: identity,
          member: member,
          phase: phase,
          completedOfficialPhase: completedOfficialPhase,
          restart: restart,
          pending: ownerPending == RecoveryIntakeReadStatus.absent
              ? officialPending
              : ownerPending,
          datasetExchange: datasetExchange,
        );
      });
    } catch (_) {
      return const _Personal.unreadable();
    } finally {
      await db.close();
    }
  }

  // -- secure storage -------------------------------------------------------

  Future<_Secure> _readSecure() async {
    Map<String, String> all;
    try {
      const storage = FlutterSecureStorage(
        aOptions: appSecureStorageOptions,
        iOptions: appIosSecureStorageOptions,
      );
      all = await storage.readAll();
    } catch (_) {
      return const _Secure.unreadable();
    }
    RecoveryIntakeReadStatus single(String key) {
      if (!all.containsKey(key)) return RecoveryIntakeReadStatus.absent;
      return all[key]!.isEmpty
          ? RecoveryIntakeReadStatus.malformed
          : RecoveryIntakeReadStatus.present;
    }

    final evidence = <RecoveryIntakeReadStatus>[];
    // secure.session: 어떤 모양도 never-bound에선 흔적.
    evidence.add(single(CommunityAuthService.sessionKey));
    // S2 중립: pending_login·consumed_callback present-valid.
    for (final k in [
      AppPrefsKeys.communityPendingLogin,
      AppPrefsKeys.communityConsumedCallback,
    ]) {
      if (!all.containsKey(k)) {
        evidence.add(RecoveryIntakeReadStatus.absent);
      } else if (all[k]!.isEmpty) {
        evidence.add(RecoveryIntakeReadStatus.malformed);
      } else {
        evidence.add(RecoveryIntakeReadStatus.absent);
      }
    }
    // consent_history: 전 계정, 어떤 값이든 흔적.
    var consentSeen = false;
    var consentBad = false;
    for (final e in all.entries) {
      if (!e.key.startsWith('community_consent_history_v1:')) continue;
      if (e.value.isEmpty) {
        consentBad = true;
        continue;
      }
      try {
        if (jsonDecode(e.value) is! Map) consentBad = true;
      } catch (_) {
        consentBad = true;
      }
      consentSeen = true;
    }
    evidence.add(
      consentBad
          ? RecoveryIntakeReadStatus.malformed
          : consentSeen
          ? RecoveryIntakeReadStatus.present
          : RecoveryIntakeReadStatus.absent,
    );
    // attestation_pending·upload_session: {scope,value} 원 슬롯.
    for (final k in [
      'community_v3_attestation_pending',
      'community_v3_upload_session',
    ]) {
      if (!all.containsKey(k)) {
        evidence.add(RecoveryIntakeReadStatus.absent);
      } else if (all[k]!.isEmpty) {
        evidence.add(RecoveryIntakeReadStatus.malformed);
      } else {
        evidence.add(
          _isScopeValueSlot(all[k]!)
              ? RecoveryIntakeReadStatus.present
              : RecoveryIntakeReadStatus.malformed,
        );
      }
    }
    // session_wait_*·session_rejected_*: {scope,value} 필수 슬롯.
    for (final prefix in [
      'community_v3_session_wait_',
      'community_v3_session_rejected_',
    ]) {
      var count = 0;
      var bad = false;
      for (final e in all.entries) {
        if (!e.key.startsWith(prefix)) continue;
        if (e.value.isEmpty || !_isScopeValueSlot(e.value)) {
          bad = true;
        } else {
          count++;
        }
      }
      evidence.add(
        bad
            ? RecoveryIntakeReadStatus.malformed
            : count > 0
            ? RecoveryIntakeReadStatus.present
            : RecoveryIntakeReadStatus.absent,
      );
    }
    evidence.add(readLegacyWriterSecure(all));
    // secure 잔여(community_*): 모름은 reject → malformed.
    var unknownSecure = 0;
    for (final k in all.keys) {
      if (!k.startsWith('community_')) continue;
      if (knownSecureKeysForIntake.contains(k) || isLegacyWriterSecureKey(k)) {
        continue;
      }
      if (knownSecurePrefixesForIntake.any(k.startsWith)) continue;
      unknownSecure++;
    }
    return _Secure(
      values: all,
      accessEvidence: evidence,
      connection: single('community_connection_v1'),
      unknownSecure: unknownSecure > 0
          ? RecoveryIntakeReadStatus.malformed
          : RecoveryIntakeReadStatus.absent,
    );
  }

  // -- prefs ----------------------------------------------------------------

  Future<_Prefs> _readPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      return _classifyPrefs(prefs);
    } catch (_) {
      return const _Prefs.unreadable();
    }
  }

  _Prefs _classifyPrefs(SharedPreferences prefs) {
    final parts = <RecoveryIntakeReadStatus>[];

    bool validJsonObject(Object? raw) {
      if (raw is! String || raw.isEmpty) return false;
      try {
        return jsonDecode(raw) is Map;
      } catch (_) {
        return false;
      }
    }

    // D250 gate cache: 정확히 4키 + neutral 상태/값만 중립.
    final gateRaw = prefs.get('community_gate_cache_v1');
    if (gateRaw == null) {
      parts.add(RecoveryIntakeReadStatus.absent);
    } else if (gateRaw is! String) {
      parts.add(RecoveryIntakeReadStatus.malformed);
    } else {
      try {
        final decoded = jsonDecode(gateRaw);
        if (decoded is! Map ||
            decoded.keys.length != 4 ||
            !{
              'state',
              'owner',
              'last_success_at',
              'verified_at',
            }.every(decoded.containsKey)) {
          parts.add(RecoveryIntakeReadStatus.present);
        } else {
          final neutral =
              {
                'mode_unselected',
                'kakao_required',
                'demo_mode',
              }.contains(decoded['state']) &&
              decoded['owner'] == null &&
              decoded['last_success_at'] == null &&
              decoded['verified_at'] is int;
          parts.add(
            neutral
                ? RecoveryIntakeReadStatus.absent
                : RecoveryIntakeReadStatus.present,
          );
        }
      } catch (_) {
        parts.add(RecoveryIntakeReadStatus.malformed);
      }
    }

    // processing identity: 있으면 흔적(D252 NOT_RUN).
    final procRaw = prefs.get('community_processing_identity_v1');
    if (procRaw == null) {
      parts.add(RecoveryIntakeReadStatus.absent);
    } else {
      parts.add(
        validJsonObject(procRaw)
            ? RecoveryIntakeReadStatus.present
            : RecoveryIntakeReadStatus.malformed,
      );
    }

    // access revision: D250 pair 재료. 단독 판정은 pair 쪽에서 합친다(여기서는
    // 값만 둔다 — pair가 맞으면 중립, 아니면 흔적/실패).
    final revRaw = prefs.get('community_access_revision_v1');
    int? revision;
    var revisionBad = false;
    if (revRaw == null || revRaw == '0' || revRaw == 0) {
      revision = 0;
    } else if (revRaw is int) {
      revision = revRaw;
    } else if (revRaw is String && revRaw.isNotEmpty) {
      final n = int.tryParse(revRaw);
      if (n != null) {
        revision = n;
      } else if (!_isUuidShape(revRaw)) {
        // UUID 모양은 pair 불일치 흔적으로 둔다(값 없음). 그 밖은 파손.
        revisionBad = true;
      }
    } else {
      revisionBad = true;
    }

    // server consent lock / client account lock / quarantine tombstone.
    final lock = prefs.get('community_server_consent_lock');
    if (lock == null || lock == 0) {
      parts.add(RecoveryIntakeReadStatus.absent);
    } else if (lock is int && lock > 0) {
      parts.add(RecoveryIntakeReadStatus.present);
    } else {
      parts.add(RecoveryIntakeReadStatus.malformed);
    }
    final clientLock = prefs.get('community_client_account_lock_v1');
    if (clientLock == null) {
      parts.add(RecoveryIntakeReadStatus.absent);
    } else {
      parts.add(
        validJsonObject(clientLock)
            ? RecoveryIntakeReadStatus.present
            : RecoveryIntakeReadStatus.malformed,
      );
    }
    final quarantined = prefs.get(AppPrefsKeys.communityOwnerQuarantined);
    if (quarantined == null || quarantined == false) {
      parts.add(RecoveryIntakeReadStatus.absent);
    } else if (quarantined == true) {
      parts.add(RecoveryIntakeReadStatus.present);
    } else {
      parts.add(RecoveryIntakeReadStatus.malformed);
    }

    // D249 확장: 기록 자체가 흔적.
    final consentLock = prefs.get(AppPrefsKeys.sharingHadValidConsent);
    if (consentLock == null || consentLock == false) {
      parts.add(RecoveryIntakeReadStatus.absent);
    } else if (consentLock == true) {
      parts.add(RecoveryIntakeReadStatus.present);
    } else {
      parts.add(RecoveryIntakeReadStatus.malformed);
    }
    // setup_progress 기록은 그 자체가 흔적이다(D252 NOT_RUN).
    // 리터럴 키 — prefs 인벤토리 정적 해석용(계약 locator와 같은 집합).
    for (final present in [
      prefs.containsKey('setup_progress.last'),
      prefs.containsKey('setup_progress.done'),
      prefs.containsKey('setup_progress.rejected'),
    ]) {
      parts.add(
        present
            ? RecoveryIntakeReadStatus.present
            : RecoveryIntakeReadStatus.absent,
      );
    }
    // D249 확장 prefix군. 각 prefix는 리터럴로 둔다
    // (prefs 인벤토리 정적 해석용 — 계약 locator와 같은 집합).
    // getKeys() 호출마다 startsWith 리터럴 하나씩만 잡히므로 루프를 펼친다.
    var sawAttestation = false;
    for (final k in prefs.getKeys()) {
      if (k.startsWith('attestation_issue_v3:')) {
        sawAttestation = true;
        break;
      }
    }
    parts.add(
      sawAttestation
          ? RecoveryIntakeReadStatus.present
          : RecoveryIntakeReadStatus.absent,
    );
    var sawCorr = false;
    for (final k in prefs.getKeys()) {
      if (k.startsWith('v3_corr:')) {
        sawCorr = true;
        break;
      }
    }
    parts.add(
      sawCorr
          ? RecoveryIntakeReadStatus.present
          : RecoveryIntakeReadStatus.absent,
    );
    // diagnostics_*는 owner 세그먼트가 unbound면 개인 진단이라 중립.
    var sawDiagnostics = false;
    for (final k in prefs.getKeys()) {
      if (k.startsWith('diagnostics_last_attempt:') &&
          k.substring('diagnostics_last_attempt:'.length).split(':').first !=
              'unbound') {
        sawDiagnostics = true;
        break;
      }
    }
    for (final k in prefs.getKeys()) {
      if (k.startsWith('diagnostics_retry:') &&
          k.substring('diagnostics_retry:'.length).split(':').first !=
              'unbound') {
        sawDiagnostics = true;
        break;
      }
    }
    for (final k in prefs.getKeys()) {
      if (k.startsWith('diagnostics_quota:') &&
          k.substring('diagnostics_quota:'.length).split(':').first !=
              'unbound') {
        sawDiagnostics = true;
        break;
      }
    }
    for (final k in prefs.getKeys()) {
      if (k.startsWith('diagnostics_health_pending:') &&
          k.substring('diagnostics_health_pending:'.length).split(':').first !=
              'unbound') {
        sawDiagnostics = true;
        break;
      }
    }
    for (final k in prefs.getKeys()) {
      if (k.startsWith('diagnostics_health_override:') &&
          k.substring('diagnostics_health_override:'.length).split(':').first !=
              'unbound') {
        sawDiagnostics = true;
        break;
      }
    }
    parts.add(
      sawDiagnostics
          ? RecoveryIntakeReadStatus.present
          : RecoveryIntakeReadStatus.absent,
    );

    final status = parts.contains(RecoveryIntakeReadStatus.malformed)
        ? RecoveryIntakeReadStatus.malformed
        : parts.contains(RecoveryIntakeReadStatus.unreadable)
        ? RecoveryIntakeReadStatus.unreadable
        : parts.contains(RecoveryIntakeReadStatus.present)
        ? RecoveryIntakeReadStatus.present
        : RecoveryIntakeReadStatus.absent;
    return _Prefs(
      status,
      revision: revision,
      revisionBad: revisionBad,
      settings: {
        AppPrefsKeys.standaloneUsername: prefs.get(
          AppPrefsKeys.standaloneUsername,
        ),
        AppPrefsKeys.officialSessionEpoch: prefs.get(
          AppPrefsKeys.officialSessionEpoch,
        ),
        AppPrefsKeys.sharingSelected: prefs.get(AppPrefsKeys.sharingSelected),
        AppPrefsKeys.communityOwnerQuarantined: prefs.get(
          AppPrefsKeys.communityOwnerQuarantined,
        ),
        DirectKakaoOwner.prefsMemberIdKey: prefs.get(
          DirectKakaoOwner.prefsMemberIdKey,
        ),
        DirectKakaoOwner.prefsOwnerRevisionKey: prefs.get(
          DirectKakaoOwner.prefsOwnerRevisionKey,
        ),
        'native_config_generation': prefs.get('native_config_generation'),
      },
    );
  }

  // -- files ----------------------------------------------------------------

  Future<_Files> _readFiles(String personalPath) async {
    RecoveryIntakeReadStatus exchange;
    var pendingExchange = false;
    try {
      final sep = Platform.pathSeparator;
      final parent = Directory(personalPath).parent;
      final base = personalPath.split(sep).last;
      var count = 0;
      try {
        await for (final e in parent.list(followLinks: false)) {
          final name = e.path.split(sep).last;
          if (name == '$base.exchange.json' ||
              name == '$base.exchange.json.tmp' ||
              name == '$base.owner-change.json' ||
              name == '$base.owner-change.json.tmp' ||
              name.startsWith('$base.exchange-good-') ||
              name.startsWith('$base.exchange-recovery')) {
            count++;
            pendingExchange = true;
          }
        }
      } catch (_) {
        throw const FileSystemException('교환 기록을 읽지 못했어요.');
      }
      try {
        final root =
            accountRecoveryRoot ?? await AccountRecoveryFiles.location();
        final type = await FileSystemEntity.type(root.path, followLinks: false);
        if (type != FileSystemEntityType.notFound) {
          if (type != FileSystemEntityType.directory) {
            throw const FileSystemException('legacy_recovery_path');
          }
          await for (final e in root.list(
            followLinks: false,
            recursive: true,
          )) {
            if (e is File) count++;
          }
        }
      } catch (_) {
        throw const FileSystemException('교환 기록을 읽지 못했어요.');
      }
      exchange = count > 0
          ? RecoveryIntakeReadStatus.present
          : RecoveryIntakeReadStatus.absent;
    } catch (_) {
      exchange = RecoveryIntakeReadStatus.unreadable;
    }

    RecoveryIntakeReadStatus captureRetry;
    try {
      final docs =
          documentsDir ?? (await getApplicationDocumentsDirectory()).path;
      final legacy = File(p.join(docs, 'community_capture_retry.json'));
      var count = 0;
      var bad = false;
      try {
        if (await legacy.exists()) {
          try {
            final decoded = jsonDecode(await legacy.readAsString());
            if (decoded is! List) {
              bad = true;
            } else if (decoded.isNotEmpty) {
              count++;
            }
          } catch (_) {
            bad = true;
          }
        }
      } catch (_) {
        throw const FileSystemException('재시도 의도를 읽지 못했어요.');
      }
      try {
        final events = Directory('${legacy.path}.events-v1');
        if (await events.exists()) {
          await for (final e in events.list(followLinks: false)) {
            if (e is File && e.path.endsWith('.json')) count++;
          }
        }
      } catch (_) {
        throw const FileSystemException('재시도 의도를 읽지 못했어요.');
      }
      if (!bad && count > 0) {
        // Preserve the presence of the original files even if an ACK has
        // retired every pending ID. The existing reader validates their bytes.
        await CaptureRetryStore.captureRetryIds(legacy);
      }
      captureRetry = bad
          ? RecoveryIntakeReadStatus.malformed
          : count > 0
          ? RecoveryIntakeReadStatus.present
          : RecoveryIntakeReadStatus.absent;
    } on FormatException {
      captureRetry = RecoveryIntakeReadStatus.malformed;
    } catch (_) {
      captureRetry = RecoveryIntakeReadStatus.unreadable;
    }
    return _Files(
      exchange: exchange,
      captureRetry: captureRetry,
      pendingExchange: pendingExchange,
    );
  }
}

/// `context` 1행이 공유 흔적이 없는 중립 상태인지 판정한다.
///
/// `legacy_adoption_intake.dart`와 `unbound_legacy_restart_judge.dart`가 단일 해석기를 공유한다.
/// - 필수 컬럼(`id`, `state`, `inactive_reason`) 부재 → [RecoveryIntakeReadStatus.unreadable]
/// - 중립 1행(`id == 1`, `state == 'inactive'`, 모든 identity 컬럼 null,
///   `inactive_reason` ∈ `{'mode_unselected', 'demo_mode', 'gate:kakao_required'}`) → [RecoveryIntakeReadStatus.absent]
/// - 그 밖의 비-중립 흔적 → [RecoveryIntakeReadStatus.present]
RecoveryIntakeReadStatus classifyLegacyContextRow(Map<String, Object?> row) {
  if (!row.containsKey('id') ||
      !row.containsKey('state') ||
      !row.containsKey('inactive_reason')) {
    return RecoveryIntakeReadStatus.unreadable;
  }
  if (row['id'] != 1 || row['state'] != 'inactive') {
    return RecoveryIntakeReadStatus.present;
  }
  const identity = [
    'contributor_fingerprint',
    'connection_id',
    'writer_epoch',
    'dataset_key',
    'consent_grant_id',
    'policy_version',
    'consent_text_sha256',
    'source_app',
    'source_mode',
    'verified_at',
  ];
  for (final c in identity) {
    // v2.7.5 스키마에 없는 컬럼은 NULL과 같다(값이 있을 수 없으므로).
    if (row.containsKey(c) && row[c] != null) {
      return RecoveryIntakeReadStatus.present;
    }
  }
  const neutralReasons = {
    'mode_unselected',
    'demo_mode',
    'gate:kakao_required',
  };
  return neutralReasons.contains(row['inactive_reason'])
      ? RecoveryIntakeReadStatus.absent
      : RecoveryIntakeReadStatus.present;
}

bool isNeutralLegacyContextRow(Map<String, Object?> row) =>
    classifyLegacyContextRow(row) == RecoveryIntakeReadStatus.absent;

// -- 내부 결과 묶음 ------------------------------------------------------------

final class _Community {
  const _Community({
    required this.identity,
    required this.producerInventory,
    required this.uuid,
    required this.incarnation,
    required this.journalTables,
    required this.receiptTables,
    required this.captureProcessing,
    required this.metaReceipts,
    required this.context,
    required this.sharedChange,
    required this.authority,
    required this.preparation,
    required this.metaAccess,
    required this.metaProgress,
    required this.datasetExchange,
    required this.leases,
    required this.recoveryTables,
    required this.unclassified,
    required this.malformedRecovery,
  });

  const _Community.unreadable()
    : identity = null,
      producerInventory = unreadableLegacyProducerInventory,
      uuid = RecoveryIntakeReadStatus.unreadable,
      incarnation = null,
      journalTables = const [RecoveryIntakeReadStatus.unreadable],
      receiptTables = const [RecoveryIntakeReadStatus.unreadable],
      captureProcessing = RecoveryIntakeReadStatus.unreadable,
      metaReceipts = RecoveryIntakeReadStatus.unreadable,
      context = RecoveryIntakeReadStatus.unreadable,
      sharedChange = RecoveryIntakeReadStatus.unreadable,
      authority = RecoveryIntakeReadStatus.unreadable,
      preparation = RecoveryIntakeReadStatus.unreadable,
      metaAccess = RecoveryIntakeReadStatus.unreadable,
      metaProgress = RecoveryIntakeReadStatus.unreadable,
      datasetExchange = RecoveryIntakeReadStatus.unreadable,
      leases = RecoveryIntakeReadStatus.unreadable,
      recoveryTables = const [RecoveryIntakeReadStatus.unreadable],
      unclassified = RecoveryIntakeReadStatus.unreadable,
      malformedRecovery = const {};

  final String? identity;
  final LegacyProducerInventory producerInventory;
  final RecoveryIntakeReadStatus uuid;
  final String? incarnation;
  final List<RecoveryIntakeReadStatus> journalTables;
  final List<RecoveryIntakeReadStatus> receiptTables;
  final RecoveryIntakeReadStatus captureProcessing;
  final RecoveryIntakeReadStatus metaReceipts;
  final RecoveryIntakeReadStatus context;
  final RecoveryIntakeReadStatus sharedChange;
  final RecoveryIntakeReadStatus authority;
  final RecoveryIntakeReadStatus preparation;
  final RecoveryIntakeReadStatus metaAccess;
  final RecoveryIntakeReadStatus metaProgress;
  final RecoveryIntakeReadStatus datasetExchange;
  final RecoveryIntakeReadStatus leases;
  final List<RecoveryIntakeReadStatus> recoveryTables;
  final RecoveryIntakeReadStatus unclassified;
  final Set<LegacyRecoveryHistoryInput> malformedRecovery;
}

final class _Personal {
  const _Personal({
    required this.identity,
    required this.member,
    required this.phase,
    required this.restart,
    required this.pending,
    required this.datasetExchange,
    this.completedOfficialPhase = false,
  });
  const _Personal.unreadable()
    : identity = null,
      member = null,
      phase = RecoveryIntakeReadStatus.unreadable,
      restart = RecoveryIntakeReadStatus.unreadable,
      pending = RecoveryIntakeReadStatus.unreadable,
      datasetExchange = RecoveryIntakeReadStatus.unreadable,
      completedOfficialPhase = false;
  final String? identity;
  final bool completedOfficialPhase;
  final Object? member;
  final RecoveryIntakeReadStatus phase;
  final RecoveryIntakeReadStatus restart;
  final RecoveryIntakeReadStatus pending;
  final RecoveryIntakeReadStatus datasetExchange;
}

final class _Secure {
  const _Secure({
    required this.values,
    required this.accessEvidence,
    required this.connection,
    required this.unknownSecure,
  });
  const _Secure.unreadable()
    : values = null,
      accessEvidence = const [RecoveryIntakeReadStatus.unreadable],
      connection = RecoveryIntakeReadStatus.unreadable,
      unknownSecure = RecoveryIntakeReadStatus.unreadable;
  final Map<String, String>? values;
  final List<RecoveryIntakeReadStatus> accessEvidence;
  final RecoveryIntakeReadStatus connection;
  final RecoveryIntakeReadStatus unknownSecure;
}

final class _Prefs {
  const _Prefs(
    this.sharedAccess, {
    this.revision,
    this.revisionBad = false,
    this.settings = const {},
  });
  const _Prefs.unreadable()
    : sharedAccess = RecoveryIntakeReadStatus.unreadable,
      revision = null,
      revisionBad = false,
      settings = const {};
  final RecoveryIntakeReadStatus sharedAccess;
  final Map<String, Object?> settings;

  /// access_denial_revision pair용. null=없음.
  final int? revision;

  /// 파손된 revision 값(단독 malformed; pair에선 불일치).
  final bool revisionBad;
}

final class _Files {
  const _Files({
    required this.exchange,
    required this.captureRetry,
    required this.pendingExchange,
  });
  const _Files.unreadable()
    : exchange = RecoveryIntakeReadStatus.unreadable,
      captureRetry = RecoveryIntakeReadStatus.unreadable,
      pendingExchange = false;
  final bool pendingExchange;
  final RecoveryIntakeReadStatus exchange;
  final RecoveryIntakeReadStatus captureRetry;
}

// -- 계약 상수 ----------------------------------------------------------------

/// v3_client_state batch/head군(→ sharedJournal, quarantined 서명체 포함).
const _v3BatchPrefixes = [
  'batch:',
  'qbatch:',
  'superseded:',
  'renewal:',
  'head:',
  'quarantined:',
];

/// v3_client_state ACK/receipt군(→ sharedReceipt).
const _v3AckPrefixes = [
  'ack:',
  'qack:',
  'late_ack:',
  'receipt:',
  'receipt_due:',
  'tracking:',
  'completion_ref:',
];

/// meta.capture_processing 정확한 키.
const _captureProcessingKeys = [
  'raw_backfill',
  'raw_backfill_retry',
  'raw_login_manual',
  'raw_login_pauses',
  'offline_capture',
  'ingest_status',
  'raw_contract_scope',
  'writer_reconnect_pending_v1',
  'manifest_scope',
];

/// meta.capture_processing 접두사.
const _captureProcessingPrefixes = [
  'consent_catchup:',
  'ccm:',
  'v3_status:',
  'fine_estimate_resend_',
  'rebuild_',
];

bool _isNoSuchTable(Object e) => e.toString().contains('no such table');

/// 서브소스 표 읽기 실패의 분류(계약 aggregation).
/// - 표 소실: base표면 required-loss → malformed, lazy표면 never-created → absent.
/// - 그 밖 읽기 실패: unreadable(절대 absent로 낮추지 않는다 — P2-1b).
/// 분류 자체는 순수 함수 시험이, 호출 지점 10곳(rows()·auth_authority·
/// auth_transition_preparation·context·leases·_v3KeyGroup·_v3Remaining·개인
/// sync_meta item·restart·dataset 교환)은 실제 DB 읽기 실패 재현 시험
/// (스키마 어긋남·실행 중 오류를 내는 view)이 지점마다 지킨다.
@visibleForTesting
RecoveryIntakeReadStatus classifyIntakeTableReadError(
  Object error, {
  required bool base,
}) {
  if (_isNoSuchTable(error)) {
    return base
        ? RecoveryIntakeReadStatus.malformed
        : RecoveryIntakeReadStatus.absent;
  }
  return RecoveryIntakeReadStatus.unreadable;
}

bool _isUuidShape(String v) {
  try {
    ControlV2Contract.instance.validate('uuid', v);
    return true;
  } catch (_) {
    return false;
  }
}

bool _isScopeValueSlot(String raw) {
  try {
    final decoded = jsonDecode(raw);
    return decoded is Map &&
        decoded['scope'] is String &&
        decoded.containsKey('value');
  } catch (_) {
    return false;
  }
}

/// leases 역할 분류(계약 sql.shared_leases 행).
bool _isPersonalLease(String name) =>
    name == 'personal_sync' || name == 'rebuild';
bool _isSharedLease(String name) =>
    name == 'consent-catchup' ||
    name.startsWith('consent-history:') ||
    name == 'upload' ||
    name.startsWith('campaign:');
