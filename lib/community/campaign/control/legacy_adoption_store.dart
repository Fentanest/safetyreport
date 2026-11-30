// optlink-4.9 CREATION-SCOPE §5 D228/D244/D246 OWNER adoption recorder (F).
//
// 통합 `legacy_adoption_gateway.dart`(통합 902f9bfd)의 `LegacyAdoptionRecorder`
// 포트를 넓힌다(R2, 수리안 가): 판정(`accepted`)과 함께 게이트웨이가
// `judgeLegacyAdoption`에 넘긴 바로 그 원 판독값(legacyRow·native 4키·OWNER
// 10키+incarnation·F6 증거)을 받는다:
// `Future<String> recordAdoption({required String logicalStore,
// required LegacyAdoptionAccepted accepted, required NativeLegacyRow legacyRow,
// required NativeRecoveryIntake native, required OwnerLegacyIntake owner,
// required LegacyTransferEvidence transfer})`.
// 통합 병합 때 포트 시그니처를 이 4인자로 넓히고 `implements`를 붙였다.
//
// recorder는 intake를 다시 읽지 않는다(Q3: 민팅된 값을 present로 읽지 않게
// 읽기 시점을 API로 분명히 — 판독은 `OwnerLegacyIntakeReader`
// (legacy_adoption_intake.dart)가 한 번만 하고, recorder는 받은 원 판독값으로
// intake digest를 계산하며 트랜잭션 안에서 incarnation 유무/일치만 단언한다).
//
// 만드는 것(§5 F3, :205–207):
// - 그 논리 store의 첫 record 슬롯(origin=route origin,
//   creationOperationId=adoptionOperationId, D; D246은 keptDbUuid 유지).
// - SQL v2 입양 영수증(phase PREPARED) + 같은 트랜잭션 meta.db_incarnation=D
//   (계약 §3·a980d4f8 genesis 규칙).
// - record를 PUBLISHED까지 maturation시킨 뒤 D를 돌려준다. 그 뒤 통합의
//   ActivationFirstBind가 ACTIVATING → SQL activated → ACTIVATED → 첫 bind를
//   간다(계약 순서 준수 + port가 받는 phase).
// bind는 부르지 않는다. record 슬롯 하나가 멱등키다: 어느 단계에서 끊겨도
// 다시 시작하면 같은 op/D를 재사용하고 두 벌 만들지 않는다.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:sqflite/sqflite.dart';

import '../../../services/file_storage.dart';
import '../../../services/sqlite_connection.dart';
import '../../community_store.dart'
    show CommunityCreationReceipt, isoUtc, newUuidV4;
import '../../creation_activation_port.dart' show creationScopeLockFile;
import 'control_recovery_types.dart'
    show NativeRecoveryIntake, RecoveryIntakeReadStatus;
import 'control_v2_codec.dart';
import 'control_v2_transport.dart';
import 'd370_alias_evidence.dart';
import 'creation_activation.dart';
import 'legacy_adoption.dart';
import 'legacy_adoption_gateway.dart'
    show
        LegacyAdoptionRecorder,
        GuardedLegacyPublication,
        GuardedD370AliasPublication,
        OwnerLegacyIntakeSource,
        LegacyTransferEvidenceSource;
import 'legacy_owner_scope.dart';
import '../../creation_scope.dart';
import '../../creation_scope_record.dart';
import '../../installation_identity_port.dart';

/// 입양 record에 묶는 intake digest의 입력 직렬화(§5 "bound to the intake
/// digest instead of preOpenInventory").
///
/// 게이트웨이가 `judgeLegacyAdoption`에 넘긴 바로 그 원 판독값과 판정이 보고한
/// read set을 결정적으로(키 정렬 canonical JSON) 직렬화한다:
/// - `legacyRow`: native status.legacyRow(`none`은 null).
/// - `native`: native 4키 intake wire 그대로(version·reads).
/// - `owner`: OWNER 10키 판독 상태 + meta.db_incarnation 원값.
/// - `transfer`: F6 판정 + 격리 manifest(종류·판독 상태·정렬한 incarnation들).
/// - `readSet`: 판정이 보고한 intakeReadSet.
/// creationOperationId·D는 record에 따로 있으므로 넣지 않는다(digest는 그
/// 입양이 어떤 관측으로 판정됐는지만 묶는다).
String legacyAdoptionIntakeCanonical({
  required NativeLegacyRow legacyRow,
  required NativeRecoveryIntake native,
  required OwnerLegacyIntake owner,
  required LegacyTransferEvidence transfer,
  required Map<String, Object?> readSet,
}) {
  final quarantine = switch (transfer.quarantine) {
    NoQuarantineManifest() => <String, Object?>{'kind': 'none'},
    QuarantineInProgress() => <String, Object?>{'kind': 'in_progress'},
    CompleteQuarantineManifests(
      :final incarnationsRead,
      :final incarnations,
    ) =>
      <String, Object?>{
        'kind': 'complete',
        'incarnationsRead': incarnationsRead.name,
        'incarnations': incarnations.toList()..sort(),
      },
  };
  return controlV2Canonical({
    'format': readSet['version'] == 2
        ? 'legacy-adoption-intake-v2'
        : 'legacy-adoption-intake-v1',
    if (readSet['version'] == 2)
      'ownerCatalogSha256':
          ((ControlV2Contract.instance.schema['x-sourceEvidenceRules'] as Map)
              ['coverage'] as Map)['catalogSha256'],

    'legacyRow': switch (legacyRow) {
      NativeLegacyRow.none => null,
      NativeLegacyRow.v275NeverBound => 'v275_never_bound',
    },
    'native': native.toWire(),
    'owner': {
      'reads': {
        for (final e in owner.adoptionReads.entries) e.key: e.value.name,
      },
      'incarnation': owner.incarnation,
    },
    'transfer': {
      'judgment': transfer.judgment.name,
      'quarantine': quarantine,
    },
    'readSet': readSet,
    if (owner.ownerEvidence case final evidence?)
      'androidOwnerEvidence': {
        'version': evidence.version,
        'digest': evidence.digest,
      },
  });
}

// An interrupted adoption must match the same reads under its exact
// previous catalog. Only the catalog field differs in this comparison.
bool _matchesPreviousCatalog(String? recorded, String intake) {
  final evidence = jsonDecode(intake) as Map<String, Object?>;
  for (final hash in const [
    '1d15cdbb45429cec5a69fdd267947c8df52ccfc9f1d1ed64ede7883516cb45ed',
    '366646808e8055b0e8dd0cba572aea905d752633be853edb9bee9021136b6abd',
    '44c60612cb10f04ffe2ab5ef6a627013447b6c90efe75c28a1488594372b9d03',
    '755eb70da3901c2feef6d1dc4b066901bbcbf4f4fdd535be3ad6cbd3efb66539',
    'a99ffbeca96d79c4646faba87b6ac5990ce672daef2defd4a5ce2ab01b7067e1',
    'b7d9a21b1ea3cdadcf7b67fbc8285a71ce80bd2df98c5e1b8d07be9c222126ee',
  ]) {
    evidence['ownerCatalogSha256'] = hash;
    if (sha256.convert(utf8.encode(controlV2Canonical(evidence))).toString() == recorded) {
      return true;
    }
  }
  return false;
}

String legacyAdoptionIntakeDigest({
  required NativeLegacyRow legacyRow,
  required NativeRecoveryIntake native,
  required OwnerLegacyIntake owner,
  required LegacyTransferEvidence transfer,
  required Map<String, Object?> readSet,
}) => sha256
    .convert(
      utf8.encode(
        legacyAdoptionIntakeCanonical(
          legacyRow: legacyRow,
          native: native,
          owner: owner,
          transfer: transfer,
          readSet: readSet,
        ),
      ),
    )
    .toString();

enum D370AliasCheckpoint { prepared, sqlCommitted, sqlPrepared, published }

/// `LegacyAdoptionRecorder` 포트(통합 902f9bfd)의 OWNER 구현.
final class FileLegacyAdoptionRecorder
    implements
        LegacyAdoptionRecorder,
        GuardedLegacyPublication,
        GuardedD370AliasPublication {
  const FileLegacyAdoptionRecorder({
    this.scopeRoot,
    this.installPort,
    this.ensureInstallPort,
    this.aliasCheckpointForTest,
  });

  /// 시험용 명시 루트(인자·생성자 주입). 없으면 플랫폼 확정 루트를 쓴다.
  final void Function(D370AliasCheckpoint)? aliasCheckpointForTest;

  final String? scopeRoot;

  /// 설치 ID strict 판독기(재개 대조). 기본은 네이티브 port.
  final Future<InstallationIdentityRead> Function()? installPort;

  /// 입양 경계의 설치 ID(계약 F2: 없으면 native가 할당, 있으면 재사용). 기본은 네이티브 port.
  /// D270: Present가 아니면 입양하지 않는다(creation_unreadable) — 판독 실패를 부재(null)로 낮추지 않는다.
  /// 이 ID가 승인 증거의 creationScopeId다(CREATION-SCOPE :64·:163).
  final Future<InstallationIdentityRead> Function()? ensureInstallPort;

  /// 입양을 기록하고 D를 돌려준다. [legacyRow]·[native]·[owner]·[transfer]는
  /// 게이트웨이가 [accepted]를 만든 `judgeLegacyAdoption`에 넘긴 바로 그 원
  /// 판독값이다. recorder는 이 값들로 판정을 다시 계산해 [accepted]와 같은지
  /// 확인한 뒤(아니면 다른 관측의 판정 → `creation_binding_mismatch`, 기록 0)
  /// 그 값들의 intake digest를 record에 기록하고, 재개 때 대조한다.
  /// 거절은 typed `CreationActivationRefused`
  /// (기존 creation_* 어휘만 — 새 사유 0):
  /// - `creation_operation_changed`: non-legacy record가 슬롯을 차지함(입양 0),
  ///   route 불일치 재개, recorder 단계에서 ACTIVATING/ACTIVATED 목격(게이트웨이 몫).
  /// - `creation_receipt_legacy`: v1 영수증(입양 0).
  /// - `creation_binding_mismatch`: 원 판독값이 [accepted]를 만들지 않음,
  ///   재개 때 intake digest 불일치, record 없는 v2 영수증, op/D 불일치, D246
  ///   기록 D와 kept 불일치, D228/D244에서 민팅된 incarnation 목격(순서 위반).
  /// - `creation_malformed`: 발행 잔재(journal/tmp/stage), 알 수 없는 별칭,
  ///   파손된 record·영수증.
  /// - `creation_foreign`: 다른 저장소 record, 설치 ID가 바뀐 재개.
  /// - `creation_unreadable`: DB 없음·읽기 실패·쓰기 실패·잠금 실패(재시도 가능).
  /// - `creation_lock_busy` / `creation_lock_changed`: 잠금 경합·변경.
  @override
  Future<String> recordAdoption({
    required String logicalStore,
    required LegacyAdoptionAccepted accepted,
    required NativeLegacyRow legacyRow,
    required NativeRecoveryIntake native,
    required OwnerLegacyIntake owner,
    required LegacyTransferEvidence transfer,
  }) async {
    // 받은 원 판독값이 이 판정을 만든 값인지 먼저 확인한다(쓰기 전, 순수 계산).
    final again = judgeLegacyAdoption(
      legacyRow: legacyRow,
      native: native,
      owner: owner,
      transfer: transfer,
    );
    if (again is! LegacyAdoptionAccepted ||
        again.route != accepted.route ||
        again.keptDbUuid != accepted.keptDbUuid ||
        controlV2Canonical(again.readSet) !=
            controlV2Canonical(accepted.readSet)) {
      throw const CreationActivationRefused('creation_binding_mismatch');
    }
    final intake = legacyAdoptionIntakeCanonical(
      legacyRow: legacyRow,
      native: native,
      owner: owner,
      transfer: transfer,
      readSet: accepted.readSet,
    );
    final intakeDigest = sha256.convert(utf8.encode(intake)).toString();
    final intakeEvidence = accepted.readSet['version'] == 2 ? intake : null;
    final String canonical;
    try {
      canonical = owner.ownerEvidence == null
          ? await CreationScopeRecord.canonicalize(logicalStore)
          : await CreationScopeRecord.canonicalizeOwnerDb(logicalStore);
    } catch (_) {
      throw const CreationActivationRefused('creation_unreadable');
    }
    final recordFile = await CreationScopeRecord.fileFor(
      canonical,
      scopeRoot: scopeRoot,
    );
    // 슬롯 디렉터리부터 확보하고 잠금을 잡는다(신규 입양과 genesis open 경합).
    try {
      await PrivateFiles.ensureDirectory(recordFile.parent);
    } catch (_) {
      throw const CreationActivationRefused('creation_unreadable');
    }
    final PrivateFileHold hold;
    try {
      hold = await PrivateFiles.holdExclusiveLock(
        creationScopeLockFile(recordFile),
      );
    } on PrivateFileHoldBusy {
      throw const CreationActivationRefused('creation_lock_busy');
    } catch (_) {
      throw const CreationActivationRefused('creation_unreadable');
    }
    try {
      Future<String> write() async {
        await _verifyHold(hold);
        final existing = await _readSlot(recordFile, canonical);
        final evidence = owner.ownerEvidence;
        if (evidence != null) {
          await evidence.verify();
          if (transfer.recheck case final recheck?) {
            final observed = await recheck();
            if (legacyAdoptionIntakeCanonical(
                  legacyRow: legacyRow,
                  native: native,
                  owner: owner,
                  transfer: observed,
                  readSet: accepted.readSet,
                ) !=
                intake) {
              throw const CreationActivationRefused(
                'creation_binding_mismatch',
              );
            }
          }
        }
        if (existing != null) {
          if (existing.aliasReceiptDigest != null) {
            throw const CreationActivationRefused('creation_binding_mismatch');
          }
          final oldDigest = existing.ownerDigest;
          if ((oldDigest != null &&
                  evidence?.matchesStored(
                        existing.ownerDigestVersion,
                        oldDigest,
                        existing.phase,
                      ) !=
                      true) ||
              (oldDigest == null && evidence?.usesSession == true)) {
            throw const CreationActivationRefused('creation_binding_mismatch');
          }
          final replayIntake = switch (oldDigest) {
            null when evidence != null => _unmarkedIntake(intake),
            String()
                when existing.ownerDigestVersion == 1 &&
                    evidence?.version == 2 =>
              _withOwnerMarker(intake, version: 1, digest: oldDigest),
            _ => intake,
          };
          return _resume(
            hold: hold,
            canonical: canonical,
            record: existing,
            accepted: accepted,
            intakeDigest: sha256.convert(utf8.encode(replayIntake)).toString(),
            intakeEvidence: intakeEvidence == null ? null : replayIntake,
            evidence: evidence,
          );
        }
        return _fresh(
          hold: hold,
          canonical: canonical,
          accepted: accepted,
          intakeDigest: intakeDigest,
          intakeEvidence: intakeEvidence,
          evidence: evidence,
        );
      }

      final evidence = owner.ownerEvidence;
      return evidence == null
          ? await write()
          : await evidence.protect(() => _holdSharedFile(canonical, write));
    } finally {
      await hold.release();
    }
  }

  @override
  Future<bool> hasPendingD370Alias(String logicalStore) async {
    final canonical = await CreationScopeRecord.canonicalize(logicalStore);
    final file = await CreationScopeRecord.fileFor(
      canonical,
      scopeRoot: scopeRoot,
    );
    final slot = await _readSlot(file, canonical);
    return slot?.aliasReceiptDigest != null &&
        const {'PREPARED', 'SQL_PREPARED'}.contains(slot?.phase);
  }

  @override
  Future<String> recordD370Alias({
    required String logicalStore,
    required NativeLegacyRow legacyRow,
    required NativeRecoveryIntake original,
    required OwnerLegacyIntake owner,
    required LegacyTransferEvidence transfer,
    required ControlV2Transport transport,
  }) async {
    final evidence = owner.ownerEvidence;
    final personalRole = evidence?.personalRole;
    if (evidence == null ||
        owner.sameAndroidOwner != true ||
        personalRole == null) {
      throw const CreationActivationRefused('creation_binding_mismatch');
    }
    final canonical = await CreationScopeRecord.canonicalizeOwnerDb(
      logicalStore,
    );
    final file = await CreationScopeRecord.fileFor(
      canonical,
      scopeRoot: scopeRoot,
    );
    await PrivateFiles.ensureDirectory(file.parent);
    final hold = await PrivateFiles.holdExclusiveLock(
      creationScopeLockFile(file),
    );
    try {
      return await evidence.protect(
        () => _holdSharedFile(canonical, () async {
          await _verifyHold(hold);
          await evidence.verify();
          final currentTransfer = await transfer.recheck?.call() ?? transfer;
          final slot = await _readSlot(file, canonical);
          if (slot != null && slot.aliasReceiptDigest == null) {
            throw const CreationActivationRefused('creation_binding_mismatch');
          }
          if (slot == null) await _checkFreshStore(canonical);
          final install = await _installForAdoption();
          final native = await transport.proposeD370Alias(personalRole);
          if (native is D370AliasProposal && slot != null) {
            throw const CreationActivationRefused('creation_binding_mismatch');
          }
          // A crash after seal can be followed by our own D/receipt SQL write.
          // Rejudge the immutable accepted vector, with current ownership and F6
          // separately rechecked under the same locks.
          final before = native is D370AliasSealed && slot != null
              ? _restoreD370Intake(native, owner)
              : owner;
          final accepted = judgeD370AliasAdoption(
            legacyRow: legacyRow,
            evidence: native,
            original: original,
            owner: before,
            transfer: currentTransfer,
          );
          if (accepted is! LegacyAdoptionAccepted) {
            throw const CreationActivationRefused('creation_binding_mismatch');
          }
          final recorded =
              jsonDecode(
                    legacyAdoptionIntakeCanonical(
                      legacyRow: legacyRow,
                      native: original,
                      owner: before,
                      transfer: currentTransfer,
                      readSet: accepted.readSet,
                    ),
                  )
                  as Map;
          final input = <String, Object?>{
            'format': d370AliasIntakeFormat,
            'operationId': native is D370AliasSealed
                ? native.operationId
                : newUuidV4(),
            'dbUuid': native is D370AliasSealed
                ? native.dbUuid
                : accepted.keptDbUuid ?? newUuidV4(),
            'owner': {
              'digest': evidence.digest,
              'incarnation': before.incarnation,
            },
            'transfer': recorded['transfer'],
            'readSet': accepted.readSet,
          };
          final sealed = switch (native) {
            D370AliasSealed() => native,
            D370AliasProposal(:final challenge) =>
              await transport.sealD370Alias(personalRole, challenge, input),
          };
          if (sealed.logicalStore != canonical ||
              sealed.installationId != install ||
              sealed.ownerDigest != evidence.digest ||
              controlV2Canonical(sealed.intake) != controlV2Canonical(input) ||
              (slot != null &&
                  (slot.operationId != sealed.operationId ||
                      slot.dbUuid != sealed.dbUuid ||
                      slot.aliasReceiptDigest != sealed.digest))) {
            throw const CreationActivationRefused('creation_binding_mismatch');
          }
          final envelope = sealed.ownerEnvelope;
          final digest = sha256.convert(utf8.encode(envelope)).toString();
          if (slot != null) {
            return _resume(
              hold: hold,
              canonical: canonical,
              record: slot,
              accepted: accepted,
              intakeDigest: digest,
              intakeEvidence: envelope,
              evidence: evidence,
            );
          }
          return _fresh(
            hold: hold,
            canonical: canonical,
            accepted: accepted,
            intakeDigest: digest,
            intakeEvidence: envelope,
            evidence: evidence,
            sealed: sealed,
          );
        }),
      );
    } finally {
      await hold.release();
    }
  }

  static OwnerLegacyIntake _restoreD370Intake(
    D370AliasSealed sealed,
    OwnerLegacyIntake current,
  ) {
    final input = sealed.intake;
    final owner = input['owner'] as Map;
    final prior = owner['incarnation'] as String?;
    if (current.incarnation != prior && current.incarnation != sealed.dbUuid) {
      throw const CreationActivationRefused('creation_db_mismatch');
    }
    final raw = (input['readSet'] as Map)['reads'] as Map;
    return OwnerLegacyIntake(
      reads: {
        for (final key in current.adoptionReads.keys)
          key: RecoveryIntakeReadStatus.values.byName(raw[key] as String),
      },
      incarnation: prior,
      sameAndroidOwner: current.sameAndroidOwner,
      ownerEvidence: current.ownerEvidence,
    );
  }

  static String _unmarkedIntake(String intake) => controlV2Canonical(
    (jsonDecode(intake) as Map)..remove('androidOwnerEvidence'),
  );

  static String _withOwnerMarker(
    String intake, {
    required int version,
    required String digest,
  }) {
    final fields = jsonDecode(intake) as Map<String, Object?>;
    fields['androidOwnerEvidence'] = {'version': version, 'digest': digest};
    return controlV2Canonical(fields);
  }

  Future<T> _holdSharedFile<T>(
    String canonical,
    Future<T> Function() body,
  ) async {
    final lease = await openAppDatabase(
      canonical,
      readOnly: true,
      singleInstance: false,
    );
    try {
      return await body();
    } finally {
      await lease.close();
    }
  }

  @override
  Future<void> finishGuardedPublication({
    required String logicalStore,
    required OwnerLegacyIntakeSource owner,
    required LegacyTransferEvidenceSource transfer,
  }) async {
    final canonical = await CreationScopeRecord.canonicalizeOwnerDb(
      logicalStore,
    );
    final file = await CreationScopeRecord.fileFor(
      canonical,
      scopeRoot: scopeRoot,
    );
    final original = await _readSlot(file, canonical);
    if (original?.aliasReceiptDigest != null) return;
    if (original?.ownerDigest == null ||
        !const ['PREPARED', 'SQL_PREPARED'].contains(original?.phase)) {
      return;
    }
    final hold = await PrivateFiles.holdExclusiveLock(
      creationScopeLockFile(file),
    );
    try {
      final record = await _readSlot(file, canonical);
      if (record?.ownerDigest == null ||
          record!.operationId != original!.operationId ||
          record.ownerDigest != original.ownerDigest) {
        throw const CreationActivationRefused('creation_binding_mismatch');
      }
      if (const ['PUBLISHED', 'ACTIVATING', 'ACTIVATED'].contains(record.phase)) {
        return;
      }
      final evidence = (await owner.read(canonical)).ownerEvidence;
      if (evidence == null ||
          !evidence.matchesStored(
            record.ownerDigestVersion,
            record.ownerDigest,
            record.phase,
          )) {
        throw const CreationActivationRefused('creation_binding_mismatch');
      }
      await evidence.protect(
        () => _holdSharedFile(canonical, () async {
          await _verifyHold(hold);
          await evidence.verify();
          final f6 = await transfer.read(canonical);
          if (f6.judgment != LegacyTransferJudgment.notTransferred ||
              f6.quarantine is QuarantineInProgress ||
              (record.origin ==
                      LegacyAdoptionRoute
                          .neverBoundIncarnationD246
                          .recordOrigin &&
                  f6.quarantine is CompleteQuarantineManifests &&
                  !_validManifest(
                    f6.quarantine as CompleteQuarantineManifests,
                    record.dbUuid,
                  ))) {
            throw const CreationActivationRefused('creation_binding_mismatch');
          }
          final db = await openAppDatabase(
            canonical,
            readOnly: true,
            singleInstance: false,
          );
          final bool hasReceipt;
          try {
            hasReceipt = await db.transaction((tx) async {
              await tx.execute('BEGIN');
              try {
                await evidence.checkSql(tx);
                final rows = await tx.query(
                  'meta',
                  columns: ['value'],
                  where: 'key=?',
                  whereArgs: ['creation_receipt'],
                );
                if (rows.isEmpty && record.phase == 'PREPARED') return false;
                if (rows.length != 1) {
                  throw const CreationActivationRefused(
                    'creation_binding_mismatch',
                  );
                }
                final raw = rows.single['value'];
                final receipt = raw is String
                    ? CommunityCreationReceipt.parse(raw)
                    : null;
                final incarnation = await tx.query(
                  'meta',
                  columns: ['value'],
                  where: 'key=?',
                  whereArgs: ['db_incarnation'],
                );
                if (receipt == null ||
                    receipt.creationOperationId != record.operationId ||
                    receipt.dbUuid != record.dbUuid ||
                    receipt.logicalStore != canonical ||
                    receipt.creator != 'legacy-adoption' ||
                    receipt.phase != 'PREPARED' ||
                    receipt.operation != record.origin ||
                    receipt.installationId != record.installationId ||
                    record.installationId == null ||
                    await _readInstall() != record.installationId ||
                    incarnation.length != 1 ||
                    incarnation.single['value'] != record.dbUuid) {
                  throw const CreationActivationRefused(
                    'creation_binding_mismatch',
                  );
                }
                return true;
              } finally {
                await tx.execute('ROLLBACK');
              }
            });
          } finally {
            await db.close();
          }
          if (!hasReceipt) return;
          await evidence.verify();
          await _verifyHold(hold);
          if (record.phase == 'PREPARED') {
            await _matureToPublished(canonical);
          } else if (record.phase == 'SQL_PREPARED') {
            await _publishOnly(canonical);
          } else {
            throw const CreationActivationRefused('creation_operation_changed');
          }
        }),
      );
    } finally {
      await hold.release();
    }
  }

  bool _validManifest(CompleteQuarantineManifests manifests, String d) =>
      (manifests.incarnationsRead == RecoveryIntakeReadStatus.absent ||
          manifests.incarnationsRead == RecoveryIntakeReadStatus.present) &&
      !manifests.incarnations.contains(d);

  Future<void> _verifyHold(PrivateFileHold hold) async {
    try {
      await hold.verify();
    } on PrivateFileHoldChanged {
      throw const CreationActivationRefused('creation_lock_changed');
    } catch (_) {
      throw const CreationActivationRefused('creation_unreadable');
    }
  }

  Future<_Slot?> _readSlot(File recordFile, String canonical) async {
    try {
      await recordFile.parent.list().toList();
    } on PathNotFoundException {
      return null;
    } catch (_) {
      throw const CreationActivationRefused('creation_unreadable');
    }
    final bool exists;
    try {
      exists = await recordFile.exists();
    } catch (_) {
      throw const CreationActivationRefused('creation_unreadable');
    }
    if (!exists) return null;
    final Map<String, Object?> decoded;
    try {
      final parsed = CreationScopeRecord.decode(
        await recordFile.readAsString(),
      );
      if (parsed == null) {
        throw const CreationActivationRefused('creation_malformed');
      }
      decoded = parsed;
    } on CreationActivationRefused {
      rethrow;
    } catch (_) {
      throw const CreationActivationRefused('creation_unreadable');
    }
    if (decoded['logicalStore'] != canonical) {
      throw const CreationActivationRefused('creation_foreign');
    }
    final op = decoded['operation'];
    final db = decoded['dbUuid'];
    final origin = decoded['origin'];
    final phase = decoded['phase'];
    if (op is! String ||
        op.isEmpty ||
        db is! String ||
        db.isEmpty ||
        origin is! String ||
        origin.isEmpty ||
        phase is! String) {
      throw const CreationActivationRefused('creation_malformed');
    }
    final content = decoded['intakeEvidence'];
    final fields = content is String ? jsonDecode(content) : null;
    final alias = fields is Map && fields['format'] == d370AliasIntakeFormat
        ? fields['receiptDigest'] as String
        : null;
    final ownerMarker = CreationScopeRecord.legacyOwnerMarker(decoded);
    final ownerDigest = ownerMarker?['digest'] as String?;
    if (ownerDigest != null &&
        (decoded['creator'] != 'legacy-adoption' || op != origin)) {
      throw const CreationActivationRefused('creation_malformed');
    }
    return _Slot(
      operationId: decoded['creationOperationId'] as String,
      dbUuid: db,
      origin: origin,
      phase: phase,
      installationId: decoded['installationId'] as String?,
      intakeDigest: decoded['intakeDigest'] as String?,
      ownerDigest: ownerDigest,
      ownerDigestVersion: ownerMarker?['version'] as int?,
      aliasReceiptDigest: alias,
    );
  }

  Future<String> _fresh({
    required PrivateFileHold hold,
    required String canonical,
    required LegacyAdoptionAccepted accepted,
    required String intakeDigest,
    required String? intakeEvidence,
    required LegacyOwnerEvidence? evidence,
    D370AliasSealed? sealed,
  }) async {
    final routeOrigin = accepted.route.recordOrigin;
    final keptDbUuid = accepted.keptDbUuid;
    await _verifyHold(hold);
    await _checkFreshStore(canonical);
    await evidence?.verify();
    final install = await _installForAdoption();
    if (sealed != null && sealed.installationId != install) {
      throw const CreationActivationRefused('creation_binding_mismatch');
    }
    final op = sealed?.operationId ?? newUuidV4();
    final d = sealed?.dbUuid ?? keptDbUuid ?? newUuidV4();
    await evidence?.verify();
    await _verifyHold(hold);
    await _writeRecord(
      canonical: canonical,
      operationId: op,
      dbUuid: d,
      origin: routeOrigin,
      installationId: install,
      intakeDigest: intakeDigest,
      intakeEvidence: intakeEvidence,
    );
    if (sealed != null) {
      aliasCheckpointForTest?.call(D370AliasCheckpoint.prepared);
    }
    await evidence?.verify();
    await _writeAdoptionReceiptTx(
      canonical: canonical,
      operationId: op,
      dbUuid: d,
      installationId: install,
      keptDbUuid: keptDbUuid,
      routeOrigin: routeOrigin,
      evidence: evidence,
    );
    if (sealed != null) {
      aliasCheckpointForTest?.call(D370AliasCheckpoint.sqlCommitted);
    }
    await evidence?.verify();
    await _verifyHold(hold);
    await _matureToPublished(canonical, alias: sealed);
    if (sealed != null) {
      aliasCheckpointForTest?.call(D370AliasCheckpoint.published);
    }
    return d;
  }

  Future<String> _resume({
    required PrivateFileHold hold,
    required String canonical,
    required _Slot record,
    required LegacyAdoptionAccepted accepted,
    required String intakeDigest,
    required String? intakeEvidence,
    required LegacyOwnerEvidence? evidence,
  }) async {
    final routeOrigin = accepted.route.recordOrigin;
    final keptDbUuid = accepted.keptDbUuid;
    if (record.origin != routeOrigin) {
      // 다른 route의 슬롯: 다른 입양이 차지함(입양 0).
      throw const CreationActivationRefused('creation_operation_changed');
    }
    if (keptDbUuid != null && record.dbUuid != keptDbUuid) {
      throw const CreationActivationRefused('creation_db_mismatch');
    }
    // 같은 관측으로 판정된 입양의 재개인지 intake digest로 대조한다(§5 intake
    // 묶음). 다른 원 판독값으로 판정된 입양은 이 슬롯을 이어 쓰지 않는다.
    if (record.intakeDigest != intakeDigest &&
        (record.aliasReceiptDigest != null ||
            intakeEvidence == null ||
            !_matchesPreviousCatalog(record.intakeDigest, intakeEvidence))) {
      throw const CreationActivationRefused('creation_binding_mismatch');
    }
    if (record.phase == 'ACTIVATING' || record.phase == 'ACTIVATED') {
      // 활성화 이후는 게이트웨이(ActivationFirstBind) 몫이다.
      throw const CreationActivationRefused('creation_operation_changed');
    }
    if (record.phase != 'PREPARED' &&
        record.phase != 'SQL_PREPARED' &&
        record.phase != 'PUBLISHED') {
      throw const CreationActivationRefused('creation_malformed');
    }
    await _verifyHold(hold);
    // F1: record의 install과 현재 install이 다르면 다른 설치다. 판독 실패는 거절(D270), 부재는 ID를 잃은 것.
    final install = await _readInstall();
    if (record.installationId != null &&
        record.installationId!.isNotEmpty &&
        install != record.installationId) {
      throw const CreationActivationRefused('creation_foreign');
    }
    await _ensureReceipt(
      canonical: canonical,
      operationId: record.operationId,
      recordPhase: record.phase,
      dbUuid: record.dbUuid,
      installationId: record.installationId,
      keptDbUuid: keptDbUuid,
      routeOrigin: routeOrigin,
      evidence: evidence,
    );
    await evidence?.verify();
    await _verifyHold(hold);
    if (record.phase == 'PREPARED') {
      await _matureToPublished(canonical);
    } else if (record.phase == 'SQL_PREPARED') {
      await _publishOnly(canonical);
    }
    return record.dbUuid;
  }

  /// 신규 입양 전제: DB 존재, v2 영수증 없음(v1이면 legacy 거절), 발행 잔재 0.
  Future<void> _checkFreshStore(String canonical) async {
    try {
      await File(canonical).parent.list().toList();
    } catch (_) {
      throw const CreationActivationRefused('creation_unreadable');
    }
    Database? db;
    try {
      db = await openAppDatabase(
        canonical,
        readOnly: true,
        singleInstance: false,
      );
    } catch (_) {
      throw const CreationActivationRefused('creation_unreadable');
    }
    try {
      List<Map<String, Object?>> rows;
      try {
        rows = await db.query(
          'meta',
          columns: ['value'],
          where: 'key = ?',
          whereArgs: ['creation_receipt'],
        );
      } catch (e) {
        if (_isNoSuchTable(e)) {
          throw const CreationActivationRefused('creation_malformed');
        }
        throw const CreationActivationRefused('creation_unreadable');
      }
      if (rows.isNotEmpty) {
        final raw = rows.single['value'];
        final receipt =
            raw is String ? CommunityCreationReceipt.parse(raw) : null;
        if (receipt == null) {
          throw const CreationActivationRefused('creation_malformed');
        }
        if (receipt.creationOperationId == null) {
          throw const CreationActivationRefused('creation_receipt_legacy');
        }
        // record 없이 v2 영수증만: 묶일 로컬 record가 없다.
        throw const CreationActivationRefused('creation_binding_mismatch');
      }
      try {
        final alias = await db.query(
          'meta',
          columns: ['value'],
          where: 'key = ?',
          whereArgs: ['control_creation_v1'],
        );
        if (alias.isNotEmpty) {
          throw const CreationActivationRefused('creation_malformed');
        }
      } catch (e) {
        if (e is CreationActivationRefused) rethrow;
        throw const CreationActivationRefused('creation_unreadable');
      }
    } finally {
      await db.close().catchError((_) {});
    }
    // 발행 잔재: journal/journal.tmp/stage 중 하나라도 있으면 artifact 거절.
    for (final p in [
      PublishPaths.journalFor(canonical),
      PublishPaths.journalTmpFor(canonical),
      PublishPaths.stageFor(canonical),
    ]) {
      if (await _siblingExists(canonical, p)) {
        throw const CreationActivationRefused('creation_malformed');
      }
    }
  }

  Future<bool> _siblingExists(String canonical, String path) async {
    try {
      final names = await File(canonical).parent.list().toList();
      return names.any((e) => e.path == path);
    } on PathNotFoundException {
      throw const CreationActivationRefused('creation_unreadable');
    } catch (_) {
      throw const CreationActivationRefused('creation_unreadable');
    }
  }

  /// 재개 대조용 strict 판독: Present → ID, Absent → null, 판독 실패(unreadable·unavailable) → 거절.
  Future<String?> _readInstall() async {
    final read = await (installPort ?? InstallationIdentityPort.inspectExisting)();
    return switch (read) {
      InstallationIdentityPresent(:final installId) => installId,
      InstallationIdentityAbsent() => null,
      _ => throw const CreationActivationRefused('creation_unreadable'),
    };
  }

  /// 새 입양의 설치 ID(F2 입양 경계). Present만 쓴다.
  Future<String> _installForAdoption() async {
    final read =
        await (ensureInstallPort ?? InstallationIdentityPort.ensureForAdoption)();
    return read is InstallationIdentityPresent
        ? read.installId
        : throw const CreationActivationRefused('creation_unreadable');
  }

  Future<void> _writeRecord({
    required String canonical,
    required String operationId,
    required String dbUuid,
    required String origin,
    required String? installationId,
    required String intakeDigest,
    required String? intakeEvidence,
  }) async {
    final recordFile = await CreationScopeRecord.fileFor(
      canonical,
      scopeRoot: scopeRoot,
    );
    try {
      await PrivateFiles.writeText(
        recordFile,
        CreationScopeRecord.encode(
          creationOperationId: operationId,
          logicalStore: canonical,
          stage: '$canonical.publish-stage',
          dbUuid: dbUuid,
          creator: 'legacy-adoption',
          operation: origin,
          installationId: installationId,
          origin: origin,
          revision: 1,
          phase: 'PREPARED',
          intakeDigest: intakeDigest,
          intakeEvidence: intakeEvidence,
        ),
      );
    } catch (_) {
      throw const CreationActivationRefused('creation_unreadable');
    }
  }

  /// SQL v2 입양 영수증 + db_incarnation을 같은 트랜잭션에 쓴다(genesis 규칙).
  /// D246은 기존 incarnation을 유지(다르면 mismatch), D228/D244는 없으면 삽입·
  /// 있으면 순서 위반으로 거절한다.
  Future<void> _writeAdoptionReceiptTx({
    required String canonical,
    required String operationId,
    required String dbUuid,
    required String? installationId,
    required String? keptDbUuid,
    required String routeOrigin,
    required LegacyOwnerEvidence? evidence,
  }) async {
    Database? db;
    try {
      db = await openAppDatabase(canonical, singleInstance: false);
    } catch (_) {
      throw const CreationActivationRefused('creation_unreadable');
    }
    try {
      await db.transaction((tx) async {
        await evidence?.checkSql(tx);
        List<Map<String, Object?>> incarnation;
        try {
          incarnation = await tx.query(
            'meta',
            columns: ['value'],
            where: 'key = ?',
            whereArgs: ['db_incarnation'],
          );
        } catch (e) {
          if (_isNoSuchTable(e)) {
            throw const CreationActivationRefused('creation_malformed');
          }
          throw const CreationActivationRefused('creation_unreadable');
        }
        if (keptDbUuid != null) {
          // D246: intake가 본 incarnation이 그대로 있어야 한다.
          if (incarnation.isEmpty ||
              incarnation.single['value'] != keptDbUuid) {
            throw const CreationActivationRefused('creation_db_mismatch');
          }
        } else {
          // D228/D244: intake 뒤에 민팅된 값이 있으면 순서 위반이다.
          if (incarnation.isNotEmpty) {
            throw const CreationActivationRefused('creation_db_mismatch');
          }
          await tx.insert('meta', {
            'key': 'db_incarnation',
            'value': dbUuid,
          });
        }
        try {
          await tx.insert('meta', {
            'key': 'creation_receipt',
            'value': jsonEncode({
              'v': 2,
              // operation 라벨은 route origin이다(FreshCreation으로 다시 쓰지 않음).
              'creator': 'legacy-adoption',
              'operation': routeOrigin,
              'created_at': isoUtc(DateTime.now()),
              'creationOperationId': operationId,
              'installationId': installationId,
              'dbUuid': dbUuid,
              'logicalStore': canonical,
              'phase': 'PREPARED',
              'revision': 1,
              'activation': null,
            }),
          });
        } catch (e) {
          if (e is CreationActivationRefused) rethrow;
          if (_isUniqueConflict(e)) {
            throw const CreationActivationRefused('creation_binding_mismatch');
          }
          throw const CreationActivationRefused('creation_unreadable');
        }
      });
    } on CreationActivationRefused {
      rethrow;
    } catch (_) {
      throw const CreationActivationRefused('creation_unreadable');
    } finally {
      await db.close().catchError((_) {});
    }
  }

  /// 끊김 재개: 영수증이 없으면 쓴다. 있으면 op/D가 record와 같아야 한다.
  Future<void> _ensureReceipt({
    required String canonical,
    required String operationId,
    required String recordPhase,
    required String dbUuid,
    required String? installationId,
    required String? keptDbUuid,
    required String routeOrigin,
    required LegacyOwnerEvidence? evidence,
  }) async {
    Database? db;
    try {
      db = await openAppDatabase(canonical, singleInstance: false);
    } catch (_) {
      throw const CreationActivationRefused('creation_unreadable');
    }
    try {
      await db.transaction((tx) async {
        await evidence?.checkSql(tx);
        final rows = await tx.query(
          'meta',
          columns: ['value'],
          where: 'key = ?',
          whereArgs: ['creation_receipt'],
        );
        if (rows.isNotEmpty) {
          final raw = rows.single['value'];
          final receipt = raw is String
              ? CommunityCreationReceipt.parse(raw)
              : null;
          if (receipt == null) {
            throw const CreationActivationRefused('creation_malformed');
          }
          if (receipt.creationOperationId == null) {
            throw const CreationActivationRefused('creation_receipt_legacy');
          }
          if (receipt.creationOperationId != operationId ||
              receipt.dbUuid != dbUuid) {
            throw const CreationActivationRefused('creation_binding_mismatch');
          }
          if (evidence != null) {
            final incarnation = await tx.query(
              'meta',
              columns: ['value'],
              where: 'key = ?',
              whereArgs: ['db_incarnation'],
            );
            if (receipt.logicalStore != canonical ||
                receipt.creator != 'legacy-adoption' ||
                receipt.phase != 'PREPARED' ||
                receipt.operation != routeOrigin ||
                receipt.installationId != installationId ||
                incarnation.length != 1 ||
                incarnation.single['value'] != dbUuid) {
              throw const CreationActivationRefused(
                'creation_binding_mismatch',
              );
            }
          }
          return;
        }
        if (evidence != null && recordPhase != 'PREPARED') {
          throw const CreationActivationRefused('creation_binding_mismatch');
        }
        List<Map<String, Object?>> incarnation;
        try {
          incarnation = await tx.query(
            'meta',
            columns: ['value'],
            where: 'key = ?',
            whereArgs: ['db_incarnation'],
          );
        } catch (e) {
          if (_isNoSuchTable(e)) {
            throw const CreationActivationRefused('creation_malformed');
          }
          throw const CreationActivationRefused('creation_unreadable');
        }
        if (keptDbUuid != null) {
          if (incarnation.isEmpty ||
              incarnation.single['value'] != dbUuid) {
            throw const CreationActivationRefused('creation_db_mismatch');
          }
        } else {
          if (incarnation.isEmpty) {
            await tx.insert('meta', {'key': 'db_incarnation', 'value': dbUuid});
          } else if (evidence != null ||
              incarnation.single['value'] != dbUuid) {
            throw const CreationActivationRefused('creation_db_mismatch');
          }
        }
        try {
          await tx.insert('meta', {
            'key': 'creation_receipt',
            'value': jsonEncode({
              'v': 2,
              'creator': 'legacy-adoption',
              'operation': routeOrigin,
              'created_at': isoUtc(DateTime.now()),
              'creationOperationId': operationId,
              'installationId': installationId,
              'dbUuid': dbUuid,
              'logicalStore': canonical,
              'phase': 'PREPARED',
              'revision': 1,
              'activation': null,
            }),
          });
        } catch (e) {
          if (e is CreationActivationRefused) rethrow;
          if (_isUniqueConflict(e)) {
            throw const CreationActivationRefused('creation_binding_mismatch');
          }
          throw const CreationActivationRefused('creation_unreadable');
        }
      });
    } on CreationActivationRefused {
      rethrow;
    } catch (error) {
      if (_isNoSuchTable(error)) {
        throw const CreationActivationRefused('creation_malformed');
      }
      throw const CreationActivationRefused('creation_unreadable');
    } finally {
      await db.close().catchError((_) {});
    }
  }

  Future<void> _matureToPublished(
    String canonical, {
    D370AliasSealed? alias,
  }) async {
    try {
      await CreationScope.advanceRecordToSqlPrepared(
        canonical,
        scopeRoot: scopeRoot,
      );
      if (alias != null) {
        aliasCheckpointForTest?.call(D370AliasCheckpoint.sqlPrepared);
      }
      await CreationScope.markRecordPublished(canonical, scopeRoot: scopeRoot);
    } on CreationScopeException catch (e) {
      throw _scopeToRefused(e);
    }
  }

  Future<void> _publishOnly(String canonical) async {
    try {
      await CreationScope.markRecordPublished(canonical, scopeRoot: scopeRoot);
    } on CreationScopeException catch (e) {
      throw _scopeToRefused(e);
    }
  }

  CreationActivationRefused _scopeToRefused(CreationScopeException e) {
    switch (e.code) {
      case CreationScopeFailure.recordMalformed:
        return const CreationActivationRefused('creation_malformed');
      case CreationScopeFailure.recordForeign:
        return const CreationActivationRefused('creation_foreign');
      case CreationScopeFailure.rootUnavailable:
      case CreationScopeFailure.parentMissing:
      case CreationScopeFailure.recordUnreadable:
      case CreationScopeFailure.writeFailed:
      case CreationScopeFailure.installationUnavailable:
        return const CreationActivationRefused('creation_unreadable');
    }
  }

  bool _isNoSuchTable(Object e) =>
      e.toString().contains('no such table');
  bool _isUniqueConflict(Object e) =>
      e.toString().contains('UNIQUE constraint failed');
}

final class _Slot {
  const _Slot({
    required this.operationId,
    required this.dbUuid,
    required this.origin,
    required this.phase,
    required this.installationId,
    required this.intakeDigest,
    required this.ownerDigest,
    required this.ownerDigestVersion,
    required this.aliasReceiptDigest,
  });
  final String operationId;
  final String dbUuid;
  final String origin;
  final String phase;
  final String? installationId;
  final String? intakeDigest;
  final String? ownerDigest;
  final int? ownerDigestVersion;
  final String? aliasReceiptDigest;
}
