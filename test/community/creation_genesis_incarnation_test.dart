// CREATION-SCOPE.md:125 "UUID D and receipt commit in SAME original genesis SQL transaction" and :203 "bound D
// equals community.db meta.db_incarnation". OWNER's genesis wrote D into the creation record, the v2 receipt
// and local_dataset_id but not meta.db_incarnation, so the bootstrap's ensureDbIncarnation minted another UUID
// and the first bind through the creation record (D253) would refuse every new install (creation_db_mismatch).
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/community/auth/bootstrap_first_bind.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/creation_identity_reader.dart';
import 'package:safetyreport/community/installation_identity_port.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() async => dir = await Directory.systemTemp.createTemp('genesis-d-'));
  tearDown(() async => dir.delete(recursive: true));

  test('new file: genesis writes D as meta.db_incarnation with the receipt; bootstrap returns that D', () async {
    final path = '${dir.path}/community.db';
    final scope = '${dir.path}/scope';
    final store = await CommunityStore.open(path: path, scopeRoot: scope);
    addTearDown(() => CommunityStore.closeForTest(path));
    final identity = await FileCreationIdentityReader(logicalStore: path, scopeRoot: scope).readCurrent();
    expect(identity, isA<CreationIdentityPresent>());
    final d = (identity as CreationIdentityPresent).dbUuid;
    final receipt = jsonDecode((await store.meta('creation_receipt'))!) as Map;
    expect(receipt['dbUuid'], d);
    expect(await store.meta('db_incarnation'), d, reason: 'bound D = meta.db_incarnation (:203)');
    expect(await AuthControlWiring.ensureDbIncarnation(store), d, reason: 'bootstrap mints nothing new');
  });

  test('reopening a created store runs no second genesis', () async {
    final path = '${dir.path}/community.db';
    final scope = '${dir.path}/scope';
    await CommunityStore.open(path: path, scopeRoot: scope);
    await CommunityStore.closeForTest(path);
    final again = await CommunityStore.open(path: path, scopeRoot: scope);
    addTearDown(() => CommunityStore.closeForTest(path));
    final identity = await FileCreationIdentityReader(logicalStore: path, scopeRoot: scope).readCurrent();
    expect(await again.meta('db_incarnation'), (identity as CreationIdentityPresent).dbUuid);
  });

  test('legacy store (v2.7.5: db_incarnation, no creation record): genesis does not run, nothing overwritten', () async {
    final path = '${dir.path}/community.db';
    const legacyD = '11111111-2222-4333-8444-555555555555';
    final raw = await databaseFactoryFfi.openDatabase(path);
    await raw.execute('CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT)');
    await raw.insert('meta', {'key': 'db_incarnation', 'value': legacyD});
    await raw.close();
    final store = await CommunityStore.open(path: path, scopeRoot: '${dir.path}/scope');
    addTearDown(() => CommunityStore.closeForTest(path));
    expect(await store.meta('db_incarnation'), legacyD);
    expect(await store.meta('creation_receipt'), isNull, reason: 'no v2 attached on ordinary open (:126)');
    expect(await AuthControlWiring.ensureDbIncarnation(store), legacyD);
  });

  // D270 kept: the receipt carries exactly the native Present value. CREATION-SCOPE B row·F1 (2.7.6 fix): genesis
  // allocates-or-reuses the installation ID through the same native call the D228 adoption boundary uses
  // (`ensureInstallationForAdoption`), writes it into the creation record, and the receipt copies the record's
  // value. It never takes the read-only inspect as the genesis source (that read could be Absent → null ID).
  test('new install: genesis secures the ID through the native allocate-or-reuse call; record and receipt carry it', () async {
    InstallationIdentityPort.genesisReadForTest = null;
    const channel = MethodChannel('com.fentanest.mysafetyreport/attestation');
    const id = '55555555-6666-4777-8888-999999999999';
    final calls = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return call.method == 'ensureInstallationForAdoption' ? {'status': 'present', 'installId': id} : null;
    });
    addTearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null));
    final path = '${dir.path}/community.db';
    final scope = '${dir.path}/scope';
    final store = await CommunityStore.open(path: path, scopeRoot: scope);
    addTearDown(() => CommunityStore.closeForTest(path));
    final identity = await FileCreationIdentityReader(logicalStore: path, scopeRoot: scope).readCurrent();
    expect(identity, isA<CreationIdentityPresent>());
    final receipt = jsonDecode((await store.meta('creation_receipt'))!) as Map;
    expect(receipt['installationId'], id);
    expect(calls, ['ensureInstallationForAdoption'], reason: 'one allocate-or-reuse call; no read-only inspect');
  });
}
