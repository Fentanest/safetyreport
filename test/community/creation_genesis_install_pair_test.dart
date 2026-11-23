// D315 check for the genesis installation-ID fix (CREATION-SCOPE B row·F1): now that the genesis record and
// receipt both carry the installation ID, the inspection's install comparison (installPairOk in
// control_bootstrap_inspection.dart) compares values in more states than before. For every normal phone state
// (first creation done or cut, activation cut at each write, adoption from v2.7.5) the creation verdict with the
// IDs filled must equal the verdict for the same state in the pre-fix shape (IDs null). A different current ID is
// still refused (the comparison is live, so the equality is not vacuous).
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/creation_scope_record.dart';
import 'package:safetyreport/community/installation_identity_port.dart';
import 'package:safetyreport/services/control_bootstrap_inspection.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _idX = '11111111-aaaa-4aaa-8aaa-111111111111';
const _idY = '22222222-bbbb-4bbb-8bbb-222222222222';
const _activation = '{"ledgerEpoch":"33333333-3333-4333-8333-333333333333"}';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late String path;
  late String scope;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('genesis-pair-');
    path = '${dir.path}/community.db';
    scope = '${dir.path}/scope';
    InstallationIdentityPort.genesisReadForTest = () async => const InstallationIdentityRead.present(_idX);
    await CommunityStore.open(path: path, scopeRoot: scope);
    await CommunityStore.closeForTest(path);
  });
  tearDown(() async => dir.delete(recursive: true));

  Future<File> recordFile() async =>
      CreationScopeRecord.fileFor(await CreationScopeRecord.canonicalize(path), scopeRoot: scope);

  /// Rewrites the real genesis record/receipt into [recordPhase]/[receiptPhase] (+origin), with [installId]
  /// in both (null = pre-fix shape).
  Future<void> shape({
    required String recordPhase,
    required String receiptPhase,
    required String? installId,
    String origin = 'original_creation',
  }) async {
    final file = await recordFile();
    final r = CreationScopeRecord.decode(await file.readAsString())!;
    await file.writeAsString(
      CreationScopeRecord.encode(
        creationOperationId: r['creationOperationId'] as String,
        logicalStore: r['logicalStore'] as String,
        stage: r['stage'] as String,
        dbUuid: r['dbUuid'] as String,
        creator: r['creator'] as String,
        operation: r['operation'] as String,
        installationId: installId,
        origin: origin,
        revision: r['revision'] as int,
        phase: recordPhase,
        activation: recordPhase.startsWith('ACTIVAT') ? _activation : null,
      ),
      flush: true,
    );
    final db = await databaseFactoryFfi.openDatabase(path);
    try {
      final rows = await db.query('meta', where: "key='creation_receipt'");
      final receipt = Map<String, Object?>.from(jsonDecode(rows.single['value'] as String) as Map)
        ..['installationId'] = installId
        ..['phase'] = receiptPhase;
      await db.update('meta', {'value': jsonEncode(receipt)}, where: "key='creation_receipt'");
    } finally {
      await db.close();
    }
  }

  Future<List<BootstrapItemState>> verdict(InstallationIdentityRead current) async {
    final found = await inspectControlBootstrapSources(
      communityPath: path,
      scopeRoot: scope,
      installPort: () async => current,
    );
    return [found.creationReceipt.state, found.activationTrace.state, found.currentGenerationTrace.state];
  }

  test('the real genesis record and receipt carry the same ID', () async {
    final r = CreationScopeRecord.decode(await (await recordFile()).readAsString())!;
    expect(r['installationId'], _idX);
    final db = await databaseFactoryFfi.openDatabase(path);
    addTearDown(db.close);
    final rows = await db.query('meta', where: "key='creation_receipt'");
    expect((jsonDecode(rows.single['value'] as String) as Map)['installationId'], _idX);
  });

  for (final (name, recordPhase, receiptPhase, origin) in [
    ('first creation done', 'PUBLISHED', 'PREPARED', 'original_creation'),
    ('first creation cut before SQL_PREPARED', 'PREPARED', 'PREPARED', 'original_creation'),
    ('first creation cut before PUBLISHED', 'SQL_PREPARED', 'PREPARED', 'original_creation'),
    ('activation cut after record ACTIVATING', 'ACTIVATING', 'PREPARED', 'original_creation'),
    ('activation cut after receipt activated', 'ACTIVATING', 'activated', 'original_creation'),
    ('activation done', 'ACTIVATED', 'activated', 'original_creation'),
    ('v2.7.5 adoption published (pre-activation)', 'PUBLISHED', 'activated', 'legacy_empty_exception'),
    ('v2.7.5 adoption cut after record ACTIVATING', 'ACTIVATING', 'activated', 'legacy_never_bound_row_D244'),
    ('v2.7.5 adoption done', 'ACTIVATED', 'activated', 'legacy_never_bound_incarnation_D246'),
  ]) {
    test('$name: verdict with IDs equals the pre-fix shape; a different current ID is refused', () async {
      final reads = <InstallationIdentityRead>[
        const InstallationIdentityRead.present(_idX),
        const InstallationIdentityRead.absent(),
        const InstallationIdentityRead.unreadable(),
        const InstallationIdentityRead.unavailable(),
      ];
      await shape(recordPhase: recordPhase, receiptPhase: receiptPhase, installId: null, origin: origin);
      final before = [for (final c in reads) await verdict(c)];
      await shape(recordPhase: recordPhase, receiptPhase: receiptPhase, installId: _idX, origin: origin);
      final after = [for (final c in reads) await verdict(c)];
      expect(after, before, reason: 'no state newly refused by carrying the ID');
      expect(after.first, everyElement(BootstrapItemState.present), reason: 'the normal phone stays approved');
      expect(
        await verdict(const InstallationIdentityRead.present(_idY)),
        everyElement(BootstrapItemState.malformed),
        reason: 'another installation (F1 C row) is still refused',
      );
    });
  }
}
