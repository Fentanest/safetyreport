// D228/D244/D246 OWNER adoption recorder (F) fail-first.
// 첫 record 슬롯 + SQL v2 입양 영수증 + 같은 트랜잭션 db_incarnation=D.
// bind는 부르지 않는다(통합 ActivationFirstBind가 이어간다).
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/control_recovery_types.dart';
import 'package:safetyreport/community/campaign/control/creation_activation.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption_store.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption_gateway.dart';
import 'package:safetyreport/community/campaign/control/legacy_owner_scope.dart';
import 'package:safetyreport/community/campaign/control/legacy_recovery_approval.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/creation_scope_record.dart';
import 'package:safetyreport/community/installation_identity_port.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _kept = '66666666-6666-4666-8666-666666666666';
const _ownerKeys = [
  'canonicalUuid',
  'personalAccountChangePhase',
  'personalAccountChangePending',
  'sharedJournal',
  'sharedReceipt',
  'sharedContext',
  'sharedAuthAuthority',
  'sharedAccessEvidence',
  'exchangeHistory',
  'recoveryHistory',
];

OwnerLegacyIntake _cleanOwner({String? incarnation}) => OwnerLegacyIntake(
  reads: {
    for (final k in _ownerKeys)
      k: (k == 'canonicalUuid' && incarnation != null)
          ? RecoveryIntakeReadStatus.present
          : RecoveryIntakeReadStatus.absent,
  },
  incarnation: incarnation,
);

NativeRecoveryIntake _cleanNative() => NativeRecoveryIntake.fromWire({
  'version': 1,
  'reads': {
    'nativeValidControlRow': 'absent',
    'creatorReceipt': 'absent',
    'activationTrace': 'absent',
    'currentGenerationTrace': 'absent',
  },
});

/// 게이트웨이가 judgeLegacyAdoption에 넘기는 원 판독값 묶음(시험용).
typedef _Inputs = ({
  NativeLegacyRow row,
  NativeRecoveryIntake native,
  OwnerLegacyIntake owner,
  LegacyTransferEvidence transfer,
});

_Inputs _inputs({
  NativeLegacyRow row = NativeLegacyRow.none,
  String? incarnation,
  LegacyQuarantineManifests quarantine = const NoQuarantineManifest(),
}) => (
  row: row,
  native: _cleanNative(),
  owner: _cleanOwner(incarnation: incarnation),
  transfer: LegacyTransferEvidence(
    judgment: LegacyTransferJudgment.notTransferred,
    quarantine: quarantine,
  ),
);

LegacyAdoptionAccepted _judgeOf(_Inputs i) =>
    judgeLegacyAdoption(
          legacyRow: i.row,
          native: i.native,
          owner: i.owner,
          transfer: i.transfer,
        )
        as LegacyAdoptionAccepted;

String _digestOf(_Inputs i, {Map<String, Object?>? readSet}) =>
    legacyAdoptionIntakeDigest(
      legacyRow: i.row,
      native: i.native,
      owner: i.owner,
      transfer: i.transfer,
      readSet: readSet ?? _judgeOf(i).readSet,
    );

const _otherA = '77777777-7777-4777-8777-777777777777';
const _otherB = '88888888-8888-4888-8888-888888888888';

/// 골든(고정 값). 손으로 쓴 canonical 바이트이며 sha256은 Dart 밖
/// (`printf '%s' … | sha256sum`)에서 계산했다. 같은 함수로 기대값을 다시
/// 만들지 않는다.
const _d228Canonical =
    '{"format":"legacy-adoption-intake-v1","legacyRow":null,'
    '"native":{"reads":{"activationTrace":"absent","creatorReceipt":"absent",'
    '"currentGenerationTrace":"absent","nativeValidControlRow":"absent"},'
    '"version":1},'
    '"owner":{"incarnation":null,"reads":{"canonicalUuid":"absent",'
    '"exchangeHistory":"absent","personalAccountChangePending":"absent",'
    '"personalAccountChangePhase":"absent","recoveryHistory":"absent",'
    '"sharedAccessEvidence":"absent","sharedAuthAuthority":"absent",'
    '"sharedContext":"absent","sharedJournal":"absent",'
    '"sharedReceipt":"absent"}},'
    '"readSet":{"reads":{"activationTrace":"absent","canonicalUuid":"absent",'
    '"creatorReceipt":"absent","currentGenerationTrace":"absent",'
    '"exchangeHistory":"absent","nativeValidControlRow":"absent",'
    '"personalAccountChangePending":"absent",'
    '"personalAccountChangePhase":"absent","recoveryHistory":"absent",'
    '"sharedAccessEvidence":"absent","sharedAuthAuthority":"absent",'
    '"sharedContext":"absent","sharedJournal":"absent",'
    '"sharedReceipt":"absent"},"version":1},'
    '"transfer":{"judgment":"notTransferred","quarantine":{"kind":"none"}}}';
const _d228Digest =
    '317679e36183fd6a808832783e90aba124c0bb202d1f1efbb91bbfb32fae85af';

/// D246 + 완료된 격리 manifest 2개(다른 incarnation)의 골든.
const _d246CompleteDigest =
    '928d7728711dbda8e02a625f369ac08462948ffe87c6afddc623eaf2ef05ea6d';

_Inputs _d246Complete() => _inputs(
  row: NativeLegacyRow.v275NeverBound,
  incarnation: _kept,
  quarantine: CompleteQuarantineManifests(
    incarnationsRead: RecoveryIntakeReadStatus.present,
    // 정렬은 digest가 한다: 순서를 거꾸로 넣는다.
    incarnations: {_otherB, _otherA},
  ),
);

final class _OwnerSource implements OwnerLegacyIntakeSource {
  const _OwnerSource(this.value);
  final OwnerLegacyIntake value;
  @override
  Future<OwnerLegacyIntake> read(String logicalStore) async => value;
}

final class _TransferSource implements LegacyTransferEvidenceSource {
  const _TransferSource(this.value);
  final LegacyTransferEvidence value;
  @override
  Future<LegacyTransferEvidence> read(String logicalStore) async => value;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late Directory scopeRoot;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dir = await Directory.systemTemp.createTemp('sr_adoption_');
    await databaseFactory.setDatabasesPath(dir.path);
    scopeRoot = await Directory('${dir.path}/iso-scope').create();
  });

  tearDownAll(() async => dir.delete(recursive: true));

  Future<String> freshDb({String? incarnation}) async {
    final path =
        '${dir.path}/community-${DateTime.now().microsecondsSinceEpoch}.db';
    final db = await databaseFactory.openDatabase(path);
    await db.execute('CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)');
    if (incarnation != null) {
      await db.insert('meta', {'key': 'db_incarnation', 'value': incarnation});
    }
    await db.close();
    return path;
  }

  Future<Map<String, Object?>> communityMeta(String path) async {
    final db = await databaseFactory.openDatabase(path);
    try {
      final rows = await db.query('meta');
      return {for (final r in rows) (r['key'] as String): r['value']};
    } finally {
      await db.close();
    }
  }

  Future<Map<String, Object?>?> readReceipt(String path) async {
    final meta = await communityMeta(path);
    final raw = meta['creation_receipt'];
    if (raw is! String) return null;
    return jsonDecode(raw) as Map<String, Object?>;
  }

  Map<String, Object?> readRecord(String canonical) {
    final key = CreationScopeRecord.keyFor(canonical);
    final file = File(
      '${scopeRoot.path}/$key${CreationScopeRecord.recordSuffix}',
    );
    return CreationScopeRecord.decode(file.readAsStringSync())!;
  }

  Future<String> canonicalOf(String path) =>
      CreationScopeRecord.canonicalize(path);

  // D270: the installation ID is the approval creationScopeId; the recorder never writes a failed read as null.
  const install = '99999999-9999-4999-8999-999999999999';
  FileLegacyAdoptionRecorder recorder() => FileLegacyAdoptionRecorder(
    scopeRoot: scopeRoot.path,
    installPort: () async => const InstallationIdentityRead.present(install),
    ensureInstallPort: () async =>
        const InstallationIdentityRead.present(install),
  );

  /// 게이트웨이와 같은 호출: 판정과 그 판정을 만든 원 판독값을 함께 넘긴다.
  Future<String> adopt(
    String path,
    _Inputs i, {
    FileLegacyAdoptionRecorder? using,
    LegacyAdoptionAccepted? accepted,
  }) =>
      (using ?? recorder()).recordAdoption(
        logicalStore: path,
        accepted: accepted ?? _judgeOf(i),
        legacyRow: i.row,
        native: i.native,
        owner: i.owner,
        transfer: i.transfer,
      );

  File recordFileOf(String canonical) => File(
    '${scopeRoot.path}/${CreationScopeRecord.keyFor(canonical)}${CreationScopeRecord.recordSuffix}',
  );

  test('D228 fresh: PUBLISHED record + v2 영수증 + D, handoff 가능', () async {
    final path = await freshDb();
    final d = await adopt(path, _inputs());
    expect(
      RegExp(
        r'^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
      ).hasMatch(d),
      isTrue,
    );
    final record = readRecord(await canonicalOf(path));
    expect(record['origin'], 'legacy_empty_exception');
    expect(record['phase'], 'PUBLISHED');
    expect(record['dbUuid'], d);
    final receipt = (await readReceipt(path))!;
    expect(receipt['v'], 2);
    expect(receipt['phase'], 'PREPARED');
    expect(receipt['creationOperationId'], record['creationOperationId']);
    expect(receipt['dbUuid'], d);
    expect((await communityMeta(path))['db_incarnation'], d);
  });

  test('D244 fresh: origin row_D244 + 새 D', () async {
    final path = await freshDb();
    final d = await adopt(path, _inputs(row: NativeLegacyRow.v275NeverBound));
    final record = readRecord(await canonicalOf(path));
    expect(record['origin'], 'legacy_never_bound_row_D244');
    expect(record['phase'], 'PUBLISHED');
    expect(record['dbUuid'], d);
    expect((await communityMeta(path))['db_incarnation'], d);
  });

  test('D246 fresh: 기존 incarnation 유지, 새 UUID 0', () async {
    final path = await freshDb(incarnation: _kept);
    final d = await adopt(
      path,
      _inputs(row: NativeLegacyRow.v275NeverBound, incarnation: _kept),
    );
    expect(d, _kept);
    final record = readRecord(await canonicalOf(path));
    expect(record['origin'], 'legacy_never_bound_incarnation_D246');
    expect(record['dbUuid'], _kept);
    expect((await communityMeta(path))['db_incarnation'], _kept);
    final receipt = (await readReceipt(path))!;
    expect(receipt['phase'], 'PREPARED');
    expect(receipt['dbUuid'], _kept);
  });

  test('install Present면 record에 남긴다', () async {
    final path = await freshDb();
    final d = await adopt(
      path,
      _inputs(),
      using: FileLegacyAdoptionRecorder(
        scopeRoot: scopeRoot.path,
        installPort: () async =>
            const InstallationIdentityRead.present('inst-9'),
        ensureInstallPort: () async =>
            const InstallationIdentityRead.present('inst-9'),
      ),
    );
    final record = readRecord(await canonicalOf(path));
    expect(record['installationId'], 'inst-9');
    expect((await readReceipt(path))!['installationId'], 'inst-9');
    expect(record['dbUuid'], d);
  });

  // D270: 입양 경계의 설치 ID가 Present가 아니면(할당 실패·판독 실패·native 없음) 입양하지 않는다.
  for (final (name, read) in [
    ('absent', const InstallationIdentityRead.absent()),
    ('unreadable', const InstallationIdentityRead.unreadable()),
    ('unavailable', const InstallationIdentityRead.unavailable()),
  ]) {
    test('D270: 입양 경계 install $name → creation_unreadable, 기록 0', () async {
      final path = await freshDb();
      await expectLater(
        adopt(
          path,
          _inputs(),
          using: FileLegacyAdoptionRecorder(
            scopeRoot: scopeRoot.path,
            installPort: () async => read,
            ensureInstallPort: () async => read,
          ),
        ),
        throwsA(
          isA<CreationActivationRefused>().having(
            (e) => e.reason,
            'reason',
            'creation_unreadable',
          ),
        ),
      );
      expect(recordFileOf(await canonicalOf(path)).existsSync(), isFalse);
      expect(await readReceipt(path), isNull);
      expect((await communityMeta(path)).containsKey('db_incarnation'), isFalse);
    });
  }

  test('E7 (D270): 승인 source는 record에서 — legacyIntakeId = adoptionOperationId, 끊긴 뒤 이어가도 같은 값', () async {
    final path = await freshDb();
    final inputs = _inputs();
    final d = await adopt(path, inputs);
    const revision = '12121212-1212-4121-8121-121212121212';
    final first = await readLegacyRecoverySource(
      logicalStore: path,
      scopeRoot: scopeRoot.path,
      sourceRevision: revision,
    );
    final canonical = await canonicalOf(path);
    final published = readRecord(canonical);
    expect(first.legacyIntakeId, published['creationOperationId']);
    expect(first.adoptionOperationId, first.legacyIntakeId);
    expect(first.creationScopeId, install);
    expect(first.dbUuid, d);
    // 끊김: record만 PREPARED로 되돌린 뒤 같은 원 판독값으로 다시 입양하면 같은 슬롯을 이어 쓴다.
    await recordFileOf(canonical).writeAsString(
      CreationScopeRecord.encode(
        creationOperationId: published['creationOperationId'] as String,
        logicalStore: canonical,
        stage: '$canonical.publish-stage',
        dbUuid: d,
        creator: 'legacy-adoption',
        operation: 'legacy_empty_exception',
        installationId: install,
        origin: 'legacy_empty_exception',
        intakeDigest: published['intakeDigest'] as String,
      ),
    );
    expect(await adopt(path, inputs), d);
    final again = await readLegacyRecoverySource(
      logicalStore: path,
      scopeRoot: scopeRoot.path,
      sourceRevision: revision,
    );
    expect(again.legacyIntakeId, first.legacyIntakeId);
    expect(again.creationScopeId, first.creationScopeId);
    expect(again.dbUuid, first.dbUuid);
    const recovery = '34343434-3434-4343-8343-343434343434';
    expect(
      again.intakeRecordSha256(recoveryId: recovery, candidateEpoch: recovery),
      first.intakeRecordSha256(recoveryId: recovery, candidateEpoch: recovery),
      reason: 'native pins this digest at the first sourceVerified',
    );
  });

  test('E7 (D270): installationId 없는 record는 승인 source가 될 수 없다', () async {
    final path = await freshDb();
    final canonical = await canonicalOf(path);
    final inputs = _inputs();
    await recordFileOf(canonical).writeAsString(
      CreationScopeRecord.encode(
        creationOperationId: '11111111-1111-4111-8111-111111111111',
        logicalStore: canonical,
        stage: '$canonical.publish-stage',
        dbUuid: '22222222-2222-4222-8222-222222222222',
        creator: 'legacy-adoption',
        operation: 'legacy_empty_exception',
        origin: 'legacy_empty_exception',
        phase: 'PUBLISHED',
        intakeDigest: _digestOf(inputs),
      ),
    );
    await expectLater(
      readLegacyRecoverySource(
        logicalStore: path,
        scopeRoot: scopeRoot.path,
        sourceRevision: '12121212-1212-4121-8121-121212121212',
      ),
      throwsA(
        isA<CreationActivationRefused>().having(
          (e) => e.reason,
          'reason',
          'creation_unreadable',
        ),
      ),
    );
  });

  for (final (name, phase, origin, reason) in [
    ('E8: PUBLISHED 전 record는 pendingResolved 근거가 아니다', 'PREPARED', 'legacy_empty_exception', 'creation_not_published'),
    ('입양이 아닌(genesis) record는 승인 source가 아니다', 'PUBLISHED', 'original_creation', 'creation_operation_changed'),
  ]) {
    test(name, () async {
      final path = await freshDb();
      final canonical = await canonicalOf(path);
      await recordFileOf(canonical).writeAsString(
        CreationScopeRecord.encode(
          creationOperationId: '11111111-1111-4111-8111-111111111111',
          logicalStore: canonical,
          stage: '$canonical.publish-stage',
          dbUuid: '22222222-2222-4222-8222-222222222222',
          creator: 'legacy-adoption',
          operation: 'legacy_empty_exception',
          installationId: install,
          origin: origin,
          phase: phase,
          intakeDigest: _digestOf(_inputs()),
        ),
      );
      await expectLater(
        readLegacyRecoverySource(
          logicalStore: path,
          scopeRoot: scopeRoot.path,
          sourceRevision: '12121212-1212-4121-8121-121212121212',
        ),
        throwsA(isA<CreationActivationRefused>().having((e) => e.reason, 'reason', reason)),
      );
    });
  }

  test('D270: 재개 때 install 판독 실패는 거절, 부재는 다른 설치', () async {
    final path = await freshDb();
    final d = await adopt(path, _inputs());
    final canonical = await canonicalOf(path);
    final published = readRecord(canonical);
    expect(published['installationId'], install);
    // record만 PREPARED로 되돌려 재개를 만든다(영수증·db_incarnation은 커밋됨).
    Future<void> rewind() => recordFileOf(canonical).writeAsString(
      CreationScopeRecord.encode(
        creationOperationId: published['creationOperationId'] as String,
        logicalStore: canonical,
        stage: '$canonical.publish-stage',
        dbUuid: d,
        creator: 'legacy-adoption',
        operation: 'legacy_empty_exception',
        installationId: install,
        origin: 'legacy_empty_exception',
        intakeDigest: published['intakeDigest'] as String,
      ),
    );
    for (final (read, reason) in [
      (const InstallationIdentityRead.unreadable(), 'creation_unreadable'),
      (const InstallationIdentityRead.unavailable(), 'creation_unreadable'),
      (const InstallationIdentityRead.absent(), 'creation_foreign'),
    ]) {
      await rewind();
      await expectLater(
        adopt(
          path,
          _inputs(),
          using: FileLegacyAdoptionRecorder(
            scopeRoot: scopeRoot.path,
            installPort: () async => read,
            ensureInstallPort: () async =>
                const InstallationIdentityRead.present(install),
          ),
        ),
        throwsA(
          isA<CreationActivationRefused>().having(
            (e) => e.reason,
            'reason',
            reason,
          ),
        ),
      );
      expect(readRecord(canonical)['phase'], 'PREPARED');
    }
  });

  test('재개: legacy PREPARED record면 같은 op/D 재사용, 두 벌 0', () async {
    final path = await freshDb();
    final canonical = await canonicalOf(path);
    const op1 = '11111111-1111-4111-8111-111111111111';
    const d1 = '22222222-2222-4222-8222-222222222222';
    // 끊김 전 기록된 슬롯: 같은 원 판독값의 intake digest(골든)를 들고 있다.
    await recordFileOf(canonical).writeAsString(
      CreationScopeRecord.encode(
        creationOperationId: op1,
        logicalStore: canonical,
        stage: '$canonical.publish-stage',
        dbUuid: d1,
        creator: 'legacy-adoption',
        operation: 'legacy_empty_exception',
        origin: 'legacy_empty_exception',
        intakeDigest: _d228Digest,
      ),
    );
    final d = await adopt(path, _inputs());
    expect(d, d1);
    final record = readRecord(canonical);
    expect(record['creationOperationId'], op1);
    expect(record['phase'], 'PUBLISHED');
    expect(record['intakeDigest'], _d228Digest);
    final receipt = (await readReceipt(path))!;
    expect(receipt['creationOperationId'], op1);
    expect(receipt['dbUuid'], d1);
  });

  Future<void> refused(
    Future<String> Function() run,
    String reason,
  ) async {
    await expectLater(
      run(),
      throwsA(
        isA<CreationActivationRefused>().having(
          (e) => e.reason,
          'reason',
          reason,
        ),
      ),
    );
  }

  test('intake digest 골든: canonical 바이트와 sha256이 고정 값이다 (R2)', () {
    final i = _inputs();
    expect(
      legacyAdoptionIntakeCanonical(
        legacyRow: i.row,
        native: i.native,
        owner: i.owner,
        transfer: i.transfer,
        readSet: _judgeOf(i).readSet,
      ),
      _d228Canonical,
    );
    expect(_digestOf(i), _d228Digest);
    expect(_digestOf(_d246Complete()), _d246CompleteDigest);
  });

  test('intake digest는 판독값 하나만 바뀌어도 달라진다 (R2)', () {
    final base = _inputs();
    final variants = <String, String>{'base': _digestOf(base)};
    void add(String name, _Inputs i, {Map<String, Object?>? readSet}) {
      variants[name] = _digestOf(
        i,
        readSet: readSet ?? _judgeOf(base).readSet,
      );
    }

    // OWNER 10키: 하나씩 다른 상태로.
    for (final k in _ownerKeys.where((k) => k != 'canonicalUuid')) {
      for (final st in [
        RecoveryIntakeReadStatus.present,
        RecoveryIntakeReadStatus.unreadable,
        RecoveryIntakeReadStatus.malformed,
      ]) {
        add(
          'owner.$k=${st.name}',
          (
            row: base.row,
            native: base.native,
            owner: OwnerLegacyIntake(
              reads: {...base.owner.reads, k: st},
              incarnation: null,
            ),
            transfer: base.transfer,
          ),
        );
      }
    }
    // incarnation 원값.
    add('owner.incarnation=kept', _inputs(incarnation: _kept));
    add('owner.incarnation=other', _inputs(incarnation: _otherA));
    // native 4키.
    for (final k in const [
      'nativeValidControlRow',
      'creatorReceipt',
      'activationTrace',
      'currentGenerationTrace',
    ]) {
      final reads = {
        for (final e in base.native.reads.entries) e.key: e.value.name,
      };
      reads[k] = 'present';
      add('native.$k', (
        row: base.row,
        native: NativeRecoveryIntake.fromWire({'version': 1, 'reads': reads}),
        owner: base.owner,
        transfer: base.transfer,
      ));
    }
    // legacyRow.
    add('legacyRow', _inputs(row: NativeLegacyRow.v275NeverBound));
    // F6 판정·격리 manifest.
    for (final j in [
      LegacyTransferJudgment.transferred,
      LegacyTransferJudgment.unresolved,
    ]) {
      add('transfer.${j.name}', (
        row: base.row,
        native: base.native,
        owner: base.owner,
        transfer: LegacyTransferEvidence(
          judgment: j,
          quarantine: const NoQuarantineManifest(),
        ),
      ));
    }
    add('quarantine.inProgress', _inputs(quarantine: const QuarantineInProgress()));
    add(
      'quarantine.complete.empty',
      _inputs(
        quarantine: CompleteQuarantineManifests(
          incarnationsRead: RecoveryIntakeReadStatus.absent,
          incarnations: const {},
        ),
      ),
    );
    add(
      'quarantine.complete.A',
      _inputs(
        quarantine: CompleteQuarantineManifests(
          incarnationsRead: RecoveryIntakeReadStatus.present,
          incarnations: const {_otherA},
        ),
      ),
    );
    add(
      'quarantine.complete.B',
      _inputs(
        quarantine: CompleteQuarantineManifests(
          incarnationsRead: RecoveryIntakeReadStatus.present,
          incarnations: const {_otherB},
        ),
      ),
    );
    add(
      'quarantine.complete.unreadable',
      _inputs(
        quarantine: CompleteQuarantineManifests(
          incarnationsRead: RecoveryIntakeReadStatus.unreadable,
          incarnations: const {},
        ),
      ),
    );
    // 보고된 read set.
    add('readSet.empty', base, readSet: const {});
    // 모든 변형이 서로 다르다(어느 판독값 하나도 digest 밖에 있지 않다).
    expect(
      variants.values.toSet(),
      hasLength(variants.length),
      reason: variants.toString(),
    );
    expect(variants['base'], _d228Digest);
    for (final e in variants.entries) {
      expect(RegExp(r'^[0-9a-f]{64}$').hasMatch(e.value), isTrue, reason: e.key);
    }
  });

  test('입양 record는 원 판독값의 intake digest(골든)를 담는다 (R2)', () async {
    var path = await freshDb();
    await adopt(path, _inputs());
    expect(readRecord(await canonicalOf(path))['intakeDigest'], _d228Digest);

    path = await freshDb(incarnation: _kept);
    final d = await adopt(path, _d246Complete());
    expect(d, _kept);
    final record = readRecord(await canonicalOf(path));
    expect(record['intakeDigest'], _d246CompleteDigest);
    expect(record['origin'], 'legacy_never_bound_incarnation_D246');
  });

  test('재개 때 digest가 다르면 같은 슬롯이라도 다른 입양 → 거절', () async {
    final path = await freshDb();
    await adopt(path, _inputs());
    final canonical = await canonicalOf(path);
    final file = recordFileOf(canonical);
    final decoded = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
    decoded['intakeDigest'] = '0' * 64;
    await file.writeAsString(jsonEncode(decoded));
    await refused(() => adopt(path, _inputs()), 'creation_binding_mismatch');
  });

  for (final catalog in const [
    'a99ffbeca96d79c4646faba87b6ac5990ce672daef2defd4a5ce2ab01b7067e1',
    '755eb70da3901c2feef6d1dc4b066901bbcbf4f4fdd535be3ad6cbd3efb66539',
    '1d15cdbb45429cec5a69fdd267947c8df52ccfc9f1d1ed64ede7883516cb45ed',
    '366646808e8055b0e8dd0cba572aea905d752633be853edb9bee9021136b6abd',
  ]) {
    test('옛 카탈로그의 입양은 같은 판독에서만 이어지고 원문을 보존한다 ${catalog.substring(0, 8)}', () async {
      _Inputs input({bool history = false}) => (
        row: NativeLegacyRow.none,
        native: _cleanNative(),
        owner: OwnerLegacyIntake(
          reads: {
            ..._cleanOwner().reads,
            if (history) 'sharedJournal': RecoveryIntakeReadStatus.present,
          },
          incarnation: null,
          sameAndroidOwner: true,
        ),
        transfer: _inputs().transfer,
      );
      final path = await freshDb();
      final d = await adopt(path, input());
      final canonical = await canonicalOf(path);
      final file = recordFileOf(canonical);
      final original = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      final currentEvidence = original['intakeEvidence'] as String;
      final oldEvidence = currentEvidence.replaceFirst(
        RegExp(r'"ownerCatalogSha256":"[0-9a-f]{64}"'),
        '"ownerCatalogSha256":"$catalog"',
      );
      expect(oldEvidence, isNot(currentEvidence));
      original['intakeEvidence'] = oldEvidence;
      original['intakeDigest'] = sha256.convert(utf8.encode(oldEvidence)).toString();
      final stored = jsonEncode(original);
      await file.writeAsString(stored);

      final changedReadSet = _judgeOf(input(history: true)).readSet;
      final originalReadSet = _judgeOf(input()).readSet;
      expect(changedReadSet['reads'], {
        ...(originalReadSet['reads'] as Map),
        'sharedJournal': 'present',
      });
      expect(changedReadSet, isNot(originalReadSet));
      await refused(
        () => adopt(path, input(history: true)),
        'creation_binding_mismatch',
      );
      expect(await file.readAsString(), stored);
      expect(await adopt(path, input()), d);
      expect(await file.readAsString(), stored);
    });
  }

  for (final sqlPhase in ['before SQL', 'after SQL']) {
    test('v1 alias slot resumes canonical publication $sqlPhase', () async {
      final path = await freshDb(incarnation: _kept);
      final canonical = await canonicalOf(path);
      final aliasDir = await Link(
        '${dir.path}/alias-${DateTime.now().microsecondsSinceEpoch}',
      ).create(dir.path);
      final aliasPath = '${aliasDir.path}/${File(path).uri.pathSegments.last}';
      final oldDigest = legacyOwnerScopeDigest([aliasPath, 'old-personal']);
      final newDigest = legacyOwnerScopeDigest([canonical, 'canonical-personal']);

      _Inputs fixture(int version, String digest, List<String> candidates) {
        late LegacyOwnerEvidence evidence;
        evidence = LegacyOwnerEvidence(
          version: version,
          digest: digest,
          oldPathDigests: candidates,
          usesSession: false,
          protect: <T>(Future<T> Function() body) => body(),
          reread: () async => evidence,
          checkSql: (_) async {},
        );
        final base = _inputs(incarnation: _kept);
        return (
          row: base.row,
          native: base.native,
          owner: OwnerLegacyIntake(
            reads: base.owner.reads,
            incarnation: _kept,
            sameAndroidOwner: true,
            ownerEvidence: evidence,
          ),
          transfer: base.transfer,
        );
      }

      final old = fixture(1, oldDigest, const []);
      final d = await adopt(aliasPath, old);
      final receipt = (await readReceipt(path))!;
      final published = readRecord(canonical);
      final recordFile = recordFileOf(canonical);
      final original = {
        ...published,
        'format': 2,
        'phase': sqlPhase == 'before SQL' ? 'PREPARED' : 'SQL_PREPARED',
        'revision': sqlPhase == 'before SQL' ? 1 : 2,
      };
      await recordFile.writeAsString(jsonEncode(original));
      if (sqlPhase == 'before SQL') {
        final db = await databaseFactory.openDatabase(path);
        await db.delete('meta', where: "key='creation_receipt'");
        await db.close();
      }
      final initialBytes = await recordFile.readAsString();
      final wrong = fixture(2, newDigest, ['b' * 64]);
      final current = fixture(2, newDigest, [oldDigest]);

      Future<void> finish(_Inputs input) => recorder().finishGuardedPublication(
        logicalStore: canonical,
        owner: _OwnerSource(input.owner),
        transfer: _TransferSource(input.transfer),
      );

      await refused(() async {
        await finish(wrong);
        return '';
      }, 'creation_binding_mismatch');
      expect(await recordFile.readAsString(), initialBytes);
      if (sqlPhase == 'before SQL') {
        await finish(current);
        expect(await readReceipt(path), isNull);
        expect(await recordFile.readAsString(), initialBytes);
        await refused(() => adopt(canonical, wrong), 'creation_binding_mismatch');
        expect(await adopt(canonical, current), d);
      } else {
        await finish(current);
        expect(await readReceipt(path), receipt);
      }
      final finalRecord = readRecord(canonical);
      expect(finalRecord['phase'], 'PUBLISHED');
      expect(finalRecord['dbUuid'], d);
      expect(finalRecord['creationOperationId'], published['creationOperationId']);
      expect(finalRecord['intakeEvidence'], published['intakeEvidence']);
    });
  }

  test('재개 때 다른 원 판독값(같은 route)이면 거절, 같은 값이면 이어감 (R2)',
      () async {
    // D246 입양이 record PREPARED 직후(영수증 전) 끊겼다. 다시 판독했더니
    // 격리 manifest가 달라졌다 — route·readSet·kept D는 같아도 관측이 다르다.
    final path = await freshDb(incarnation: _kept);
    final canonical = await canonicalOf(path);
    const op1 = '11111111-1111-4111-8111-111111111111';
    await recordFileOf(canonical).writeAsString(
      CreationScopeRecord.encode(
        creationOperationId: op1,
        logicalStore: canonical,
        stage: '$canonical.publish-stage',
        dbUuid: _kept,
        creator: 'legacy-adoption',
        operation: 'legacy_never_bound_incarnation_D246',
        origin: 'legacy_never_bound_incarnation_D246',
        intakeDigest: _d246CompleteDigest,
      ),
    );
    final changed = _inputs(
      row: NativeLegacyRow.v275NeverBound,
      incarnation: _kept,
    );
    // 판정만 보면 같은 입양이다.
    expect(_judgeOf(changed).route, _judgeOf(_d246Complete()).route);
    expect(_judgeOf(changed).keptDbUuid, _kept);
    expect(_judgeOf(changed).readSet, _judgeOf(_d246Complete()).readSet);
    await refused(() => adopt(path, changed), 'creation_binding_mismatch');
    expect(await readReceipt(path), isNull);
    expect(readRecord(canonical)['phase'], 'PREPARED');

    expect(await adopt(path, _d246Complete()), _kept);
    final record = readRecord(canonical);
    expect(record['creationOperationId'], op1);
    expect(record['phase'], 'PUBLISHED');
    expect((await readReceipt(path))!['creationOperationId'], op1);
  });

  test('원 판독값이 그 판정을 만들지 않으면 기록 0 (R2)', () async {
    final path = await freshDb();
    // D228 판정에 D244 원 판독값(legacyRow)을 붙여 넘김.
    await refused(
      () => adopt(
        path,
        _inputs(row: NativeLegacyRow.v275NeverBound),
        accepted: _judgeOf(_inputs()),
      ),
      'creation_binding_mismatch',
    );
    // 판정이 거절되는 원 판독값(흔적 present)을 붙여 넘김.
    final traced = _inputs();
    await refused(
      () => adopt(
        path,
        (
          row: traced.row,
          native: traced.native,
          owner: OwnerLegacyIntake(
            reads: {
              ...traced.owner.reads,
              'sharedJournal': RecoveryIntakeReadStatus.present,
            },
            incarnation: null,
          ),
          transfer: traced.transfer,
        ),
        accepted: _judgeOf(traced),
      ),
      'creation_binding_mismatch',
    );
    // D246 판정에 다른 incarnation의 원 판독값.
    await refused(
      () => adopt(
        path,
        _inputs(row: NativeLegacyRow.v275NeverBound, incarnation: _otherA),
        accepted: _judgeOf(
          _inputs(row: NativeLegacyRow.v275NeverBound, incarnation: _kept),
        ),
      ),
      'creation_binding_mismatch',
    );
    expect(recordFileOf(await canonicalOf(path)).existsSync(), isFalse);
    expect(await readReceipt(path), isNull);
    expect((await communityMeta(path)).containsKey('db_incarnation'), isFalse);
  });

  test('영수증 커밋 뒤 끊김 → 재판정 입양은 못 하고 open이 이어 발행한다 (R4)',
      () async {
    // 입양 영수증 트랜잭션(영수증 + db_incarnation=D)은 커밋됐고 record
    // maturation(PREPARED → SQL_PREPARED → PUBLISHED) 전에 끊긴 상태.
    // recorder가 실제로 쓴 바이트에서 시작해 record만 PREPARED 모양으로 되돌린다.
    final path = await freshDb();
    final d = await adopt(path, _inputs());
    final canonical = await canonicalOf(path);
    final published = readRecord(canonical);
    final op = published['creationOperationId'] as String;
    await recordFileOf(canonical).writeAsString(
      CreationScopeRecord.encode(
        creationOperationId: op,
        logicalStore: canonical,
        stage: '$canonical.publish-stage',
        dbUuid: d,
        creator: 'legacy-adoption',
        operation: 'legacy_empty_exception',
        installationId: published['installationId'] as String?,
        origin: 'legacy_empty_exception',
        intakeDigest: _d228Digest,
      ),
    );
    expect(readRecord(canonical)['phase'], 'PREPARED');
    final receiptBefore = (await readReceipt(path))!;
    expect(receiptBefore['creationOperationId'], op);
    expect((await communityMeta(path))['db_incarnation'], d);

    // 다시 판독하면 incarnation이 present다. E5(D268)부터 지문 관측 없는
    // incarnation도 판정상 D246(D 유지)으로 수락되므로, 새 입양·새 ID 0은
    // recorder가 지킨다: 슬롯을 차지한 record의 origin(legacy_empty_exception)이
    // 재판정 route(D246)와 달라 creation_operation_changed로 거절하고 아무것도
    // 바꾸지 않는다.
    final reread = _inputs(incarnation: d);
    final rejudged = _judgeOf(reread);
    expect(rejudged.route, LegacyAdoptionRoute.neverBoundIncarnationD246);
    expect(rejudged.keptDbUuid, d);
    await expectLater(
      adopt(path, reread, accepted: rejudged),
      throwsA(
        isA<CreationActivationRefused>().having(
          (e) => e.reason,
          'reason',
          'creation_operation_changed',
        ),
      ),
    );
    expect(readRecord(canonical)['phase'], 'PREPARED');
    expect(readRecord(canonical)['creationOperationId'], op);
    expect((await readReceipt(path))!['creationOperationId'], op);
    expect((await communityMeta(path))['db_incarnation'], d);

    // 보통 open이 receipt·record 바인딩을 확인하고 같은 op/D로 이어 발행한다.
    final store = await CommunityStore.open(
      path: path,
      factory: databaseFactoryFfi,
      scopeRoot: scopeRoot.path,
    );
    addTearDown(() async {
      try {
        await CommunityStore.closeForTest(path);
      } catch (_) {}
    });
    final rows = await store.db.query(
      'meta',
      where: 'key IN (?, ?)',
      whereArgs: ['creation_receipt', 'db_incarnation'],
    );
    final meta = {for (final r in rows) r['key'] as String: r['value']};
    expect(meta['db_incarnation'], d);
    final receipt = jsonDecode(meta['creation_receipt'] as String) as Map;
    expect(receipt['creationOperationId'], op);
    expect(receipt['dbUuid'], d);
    expect(receipt['operation'], 'legacy_empty_exception');
    final after = readRecord(canonical);
    expect(after['phase'], 'PUBLISHED');
    expect(after['creationOperationId'], op);
    expect(after['dbUuid'], d);
    expect(after['origin'], 'legacy_empty_exception');
    expect(after['intakeDigest'], _d228Digest);
  });

  test('non-legacy record가 있으면 입양 0', () async {
    final path = await freshDb();
    final canonical = await canonicalOf(path);
    await recordFileOf(canonical).writeAsString(
      CreationScopeRecord.encode(
        creationOperationId: '33333333-3333-4333-8333-333333333333',
        logicalStore: canonical,
        stage: '$canonical.publish-stage',
        dbUuid: '44444444-4444-4444-8444-444444444444',
        creator: 'community-store',
        operation: 'first-open',
      ),
    );
    await refused(
      () => adopt(path, _inputs()),
      'creation_operation_changed',
    );
  });

  test('v1 영수증이면 입양 0', () async {
    final path = await freshDb();
    final db = await databaseFactory.openDatabase(path);
    await db.insert('meta', {
      'key': 'creation_receipt',
      'value': jsonEncode({
        'v': 1,
        'creator': 'c',
        'operation': 'o',
        'created_at': 't',
      }),
    });
    await db.close();
    await refused(
      () => adopt(path, _inputs()),
      'creation_receipt_legacy',
    );
  });

  test('발행 잔재(journal)가 있으면 입양 0', () async {
    final path = await freshDb();
    await File('$path.publish-journal').writeAsString('{"phase":"planned"}');
    try {
      await refused(
        () => adopt(path, _inputs()),
        'creation_malformed',
      );
    } finally {
      await File('$path.publish-journal').delete();
    }
  });

  test('D246 다른 D면 거절, D228 incarnation 선행이면 거절', () async {
    // D246: DB incarnation이 kept와 다르면 creation_db_mismatch.
    var path = await freshDb(incarnation: '55555555-5555-4555-8555-555555555555');
    await refused(
      () => adopt(
        path,
        _inputs(row: NativeLegacyRow.v275NeverBound, incarnation: _kept),
      ),
      'creation_db_mismatch',
    );
    // D228: intake 뒤 민팅된 incarnation이 있으면 순서 위반 → 거절.
    path = await freshDb(incarnation: _kept);
    await refused(
      () => adopt(path, _inputs()),
      'creation_db_mismatch',
    );
  });

  test('route가 record와 다르면 거절', () async {
    final path = await freshDb();
    final canonical = await canonicalOf(path);
    await recordFileOf(canonical).writeAsString(
      CreationScopeRecord.encode(
        creationOperationId: '11111111-1111-4111-8111-111111111111',
        logicalStore: canonical,
        stage: '$canonical.publish-stage',
        dbUuid: '22222222-2222-4222-8222-222222222222',
        creator: 'legacy-adoption',
        operation: 'legacy_empty_exception',
        origin: 'legacy_empty_exception',
      ),
    );
    await refused(
      () => adopt(path, _inputs(row: NativeLegacyRow.v275NeverBound)),
      'creation_operation_changed',
    );
  });
}
