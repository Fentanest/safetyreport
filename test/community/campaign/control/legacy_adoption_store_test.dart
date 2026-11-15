// D228/D244/D246 OWNER adoption recorder (F) fail-first.
// 첫 record 슬롯 + SQL v2 입양 영수증 + 같은 트랜잭션 db_incarnation=D.
// bind는 부르지 않는다(통합 ActivationFirstBind가 이어간다).
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/control_recovery_types.dart';
import 'package:safetyreport/community/campaign/control/creation_activation.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption_store.dart';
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

LegacyAdoptionAccepted _judge({
  NativeLegacyRow row = NativeLegacyRow.none,
  String? incarnation,
}) {
  final j = judgeLegacyAdoption(
    legacyRow: row,
    native: _cleanNative(),
    owner: _cleanOwner(incarnation: incarnation),
    transfer: const LegacyTransferEvidence(
      judgment: LegacyTransferJudgment.notTransferred,
      quarantine: NoQuarantineManifest(),
    ),
  );
  return j as LegacyAdoptionAccepted;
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

  FileLegacyAdoptionRecorder recorder() =>
      FileLegacyAdoptionRecorder(scopeRoot: scopeRoot.path);

  test('D228 fresh: PUBLISHED record + v2 영수증 + D, handoff 가능', () async {
    final path = await freshDb();
    final d = await recorder().recordAdoption(
      logicalStore: path,
      accepted: _judge(),
    );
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
    final d = await recorder().recordAdoption(
      logicalStore: path,
      accepted: _judge(row: NativeLegacyRow.v275NeverBound),
    );
    final record = readRecord(await canonicalOf(path));
    expect(record['origin'], 'legacy_never_bound_row_D244');
    expect(record['phase'], 'PUBLISHED');
    expect(record['dbUuid'], d);
    expect((await communityMeta(path))['db_incarnation'], d);
  });

  test('D246 fresh: 기존 incarnation 유지, 새 UUID 0', () async {
    final path = await freshDb(incarnation: _kept);
    final d = await recorder().recordAdoption(
      logicalStore: path,
      accepted: _judge(
        row: NativeLegacyRow.v275NeverBound,
        incarnation: _kept,
      ),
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
    final d = await FileLegacyAdoptionRecorder(
      scopeRoot: scopeRoot.path,
      installPort: () async =>
          const InstallationIdentityRead.present('inst-9'),
    ).recordAdoption(logicalStore: path, accepted: _judge());
    final record = readRecord(await canonicalOf(path));
    expect(record['installationId'], 'inst-9');
    expect(record['dbUuid'], d);
  });

  test('재개: legacy PREPARED record면 같은 op/D 재사용, 두 벌 0', () async {
    final path = await freshDb();
    final canonical = await canonicalOf(path);
    const op1 = '11111111-1111-4111-8111-111111111111';
    const d1 = '22222222-2222-4222-8222-222222222222';
    final accepted = _judge();
    final file = File(
      '${scopeRoot.path}/${CreationScopeRecord.keyFor(canonical)}${CreationScopeRecord.recordSuffix}',
    );
    // 끊김 전 기록된 슬롯: 같은 intake digest를 들고 있다.
    await file.writeAsString(
      CreationScopeRecord.encode(
        creationOperationId: op1,
        logicalStore: canonical,
        stage: '$canonical.publish-stage',
        dbUuid: d1,
        creator: 'legacy-adoption',
        operation: 'legacy_empty_exception',
        origin: 'legacy_empty_exception',
        intakeDigest: legacyAdoptionIntakeDigest(
          origin: 'legacy_empty_exception',
          creationOperationId: op1,
          dbUuid: d1,
          readSet: accepted.readSet,
        ),
      ),
    );
    final d = await recorder().recordAdoption(
      logicalStore: path,
      accepted: accepted,
    );
    expect(d, d1);
    final record = readRecord(canonical);
    expect(record['creationOperationId'], op1);
    expect(record['phase'], 'PUBLISHED');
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

  test('입양 record는 intake digest를 담고 재개 때 대조한다 (P2-2)', () async {
    final path = await freshDb();
    final accepted = _judge();
    final d = await recorder().recordAdoption(
      logicalStore: path,
      accepted: accepted,
    );
    final record = readRecord(await canonicalOf(path));
    final expected = legacyAdoptionIntakeDigest(
      origin: 'legacy_empty_exception',
      creationOperationId: record['creationOperationId'] as String,
      dbUuid: d,
      readSet: accepted.readSet,
    );
    expect(record['intakeDigest'], expected);

    // digest가 다르면 같은 슬롯이라도 다른 입양이다 → 거절.
    final canonical = await canonicalOf(path);
    final file = File(
      '${scopeRoot.path}/${CreationScopeRecord.keyFor(canonical)}${CreationScopeRecord.recordSuffix}',
    );
    final raw = await file.readAsString();
    final decoded = jsonDecode(raw) as Map<String, dynamic>;
    decoded['intakeDigest'] = '0' * 64;
    await file.writeAsString(jsonEncode(decoded));
    await refused(
      () => recorder().recordAdoption(logicalStore: path, accepted: accepted),
      'creation_binding_mismatch',
    );
  });

  test('non-legacy record가 있으면 입양 0', () async {
    final path = await freshDb();
    final canonical = await canonicalOf(path);
    final file = File(
      '${scopeRoot.path}/${CreationScopeRecord.keyFor(canonical)}${CreationScopeRecord.recordSuffix}',
    );
    await file.writeAsString(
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
      () => recorder().recordAdoption(logicalStore: path, accepted: _judge()),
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
      () => recorder().recordAdoption(logicalStore: path, accepted: _judge()),
      'creation_receipt_legacy',
    );
  });

  test('발행 잔재(journal)가 있으면 입양 0', () async {
    final path = await freshDb();
    await File('$path.publish-journal').writeAsString('{"phase":"planned"}');
    try {
      await refused(
        () =>
            recorder().recordAdoption(logicalStore: path, accepted: _judge()),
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
      () => recorder().recordAdoption(
        logicalStore: path,
        accepted: _judge(
          row: NativeLegacyRow.v275NeverBound,
          incarnation: _kept,
        ),
      ),
      'creation_db_mismatch',
    );
    // D228: intake 뒤 민팅된 incarnation이 있으면 순서 위반 → 거절.
    path = await freshDb(incarnation: _kept);
    await refused(
      () => recorder().recordAdoption(logicalStore: path, accepted: _judge()),
      'creation_db_mismatch',
    );
  });

  test('route가 record와 다르면 거절', () async {
    final path = await freshDb();
    final canonical = await canonicalOf(path);
    final file = File(
      '${scopeRoot.path}/${CreationScopeRecord.keyFor(canonical)}${CreationScopeRecord.recordSuffix}',
    );
    await file.writeAsString(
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
      () => recorder().recordAdoption(
        logicalStore: path,
        accepted: _judge(row: NativeLegacyRow.v275NeverBound),
      ),
      'creation_operation_changed',
    );
  });
}
