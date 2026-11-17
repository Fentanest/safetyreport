// CREATION-SCOPE B row·F1: a new genesis allocates or reuses the installation ID and writes the record and the SQL
// v2 receipt with that ID Present. Before the fix ensureForOpen wrote the record without an ID and _insertV2 read
// the ID with the read-only inspect, writing null when it was Absent — a phone whose shared store was created
// before any installation ID existed got a receipt with a null ID (unreadable at every later judgment).
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_assembly.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/creation_scope.dart';
import 'package:safetyreport/community/creation_scope_record.dart';
import 'package:safetyreport/community/installation_identity_port.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _channel = MethodChannel('com.fentanest.mysafetyreport/attestation');
const _idA = '11111111-aaaa-4aaa-8aaa-111111111111';
const _idB = '22222222-bbbb-4bbb-8bbb-222222222222';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late String path;
  late String scope;
  late List<String> calls;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('genesis-install-');
    path = '${dir.path}/community.db';
    scope = '${dir.path}/scope';
    calls = [];
    // Exercise the real port → channel path (no host stand-in).
    InstallationIdentityPort.genesisReadForTest = null;
  });
  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(_channel, null);
    await CommunityStore.closeForTest(path);
    await dir.delete(recursive: true);
  });

  /// Native stand-in: `ensureInstallationForAdoption` answers [reply]; anything else is unhandled.
  void native(Object? Function() reply) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(_channel, (call) async {
      calls.add(call.method);
      if (call.method != 'ensureInstallationForAdoption') return null;
      final r = reply();
      if (r is Exception) throw r;
      return r;
    });
  }

  Future<Map<String, Object?>?> readRecord() async {
    final file = await CreationScopeRecord.fileFor(await CreationScopeRecord.canonicalize(path), scopeRoot: scope);
    if (!await file.exists()) return null;
    return CreationScopeRecord.decode(await file.readAsString());
  }

  Future<List<String>> leftovers() async => [
        for (final e in await dir.list(recursive: true).toList())
          if (e is File) e.path.substring(dir.path.length),
      ]..sort();

  test('ID Absent before genesis: native allocates once; record and receipt hold the same ID', () async {
    native(() => {'status': 'present', 'installId': _idA});
    final store = await CommunityStore.open(path: path, scopeRoot: scope);
    final record = (await readRecord())!;
    final receipt = jsonDecode((await store.meta('creation_receipt'))!) as Map;
    expect(record['installationId'], _idA);
    expect(receipt['installationId'], _idA);
    expect(receipt['creationOperationId'], record['creationOperationId']);
    expect(receipt['dbUuid'], record['dbUuid']);
    expect(record['phase'], 'PUBLISHED', reason: 'the ID survives SQL_PREPARED → PUBLISHED');
    expect(calls, ['ensureInstallationForAdoption'], reason: 'exactly one allocate-or-reuse call');
  });

  for (final (name, reply) in <(String, Object? Function())>[
    ('absent after ensure', () => {'status': 'absent'}),
    ('unreadable', () => {'status': 'unreadable'}),
    ('corrupt', () => {'status': 'corrupt'}),
    ('lockUnavailable', () => {'status': 'lockUnavailable'}),
    ('no handler (null reply)', () => null),
    ('channel error', () => PlatformException(code: 'boom')),
  ]) {
    test('ID not secured ($name): genesis 0, typed installationUnavailable; the next open retries', () async {
      native(reply);
      Object? error;
      try {
        await CommunityStore.open(path: path, scopeRoot: scope);
      } catch (e) {
        error = e;
      }
      expect(error, isA<CreationScopeException>());
      expect((error as CreationScopeException).code, CreationScopeFailure.installationUnavailable);
      expect(CommunityAssembly.openFailureCode(error), 'community_creation_installation_unavailable');
      expect(await leftovers(), isEmpty, reason: 'no DB file, -wal/-shm, journal, record or record tmp/bak');
      expect(Directory(scope).existsSync(), isFalse, reason: 'not even the record directory');

      native(() => {'status': 'present', 'installId': _idB});
      final store = await CommunityStore.open(path: path, scopeRoot: scope);
      final receipt = jsonDecode((await store.meta('creation_receipt'))!) as Map;
      expect(receipt['installationId'], _idB);
      expect((await readRecord())!['installationId'], _idB);
    });
  }

  test('crash after the record write, before any DB file: reopen continues the same op, D and ID (port not re-read)', () async {
    final binding = await CreationScope.ensureForOpen(
      path,
      scopeRoot: scope,
      installPort: () async => const InstallationIdentityRead.present(_idA),
    );
    expect(File(path).existsSync(), isFalse);
    // Even if the native value changed or became unreadable, the receipt takes the record's ID.
    native(() => {'status': 'present', 'installId': _idB});
    final store = await CommunityStore.open(path: path, scopeRoot: scope);
    final receipt = jsonDecode((await store.meta('creation_receipt'))!) as Map;
    expect(receipt['creationOperationId'], binding.creationOperationId);
    expect(receipt['dbUuid'], binding.dbUuid);
    expect(receipt['installationId'], _idA);
    expect(await store.meta('db_incarnation'), binding.dbUuid);
    expect(calls, isEmpty, reason: 'resume reads the ID from the record, not the port');
  });

  test('crash after the DB file was created, before the genesis commit: reopen continues the same op, D and ID', () async {
    final binding = await CreationScope.ensureForOpen(
      path,
      scopeRoot: scope,
      installPort: () async => const InstallationIdentityRead.present(_idA),
    );
    final raw = await databaseFactoryFfi.openDatabase(path);
    await raw.execute('CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT NOT NULL)');
    await raw.close();
    native(() => {'status': 'unreadable'});
    final store = await CommunityStore.open(path: path, scopeRoot: scope);
    final receipt = jsonDecode((await store.meta('creation_receipt'))!) as Map;
    expect(receipt['creationOperationId'], binding.creationOperationId);
    expect(receipt['dbUuid'], binding.dbUuid);
    expect(receipt['installationId'], _idA);
    expect(calls, isEmpty);
  });

  // A record without an installation ID was only ever written by internal test builds (v2.7.5 has no creation
  // record writer). It is not continued and not rewritten: genesis refuses with recordMalformed every time.
  Future<String> writeIdlessRecord() async {
    final canonical = await CreationScopeRecord.canonicalize(path);
    final file = await CreationScopeRecord.fileFor(canonical, scopeRoot: scope);
    await file.parent.create(recursive: true);
    final raw = CreationScopeRecord.encode(
      creationOperationId: '33333333-3333-4333-8333-333333333333',
      logicalStore: canonical,
      stage: '$canonical.publish-stage',
      dbUuid: '44444444-4444-4444-8444-444444444444',
      creator: 'community-store',
      operation: 'first-open',
    );
    await file.writeAsString(raw, flush: true);
    return raw;
  }

  test('ID-less record (internal builds), no DB file: refused recordMalformed; no DB file; record untouched', () async {
    final before = await writeIdlessRecord();
    native(() => {'status': 'present', 'installId': _idA});
    await expectLater(
      CommunityStore.open(path: path, scopeRoot: scope),
      throwsA(isA<CreationScopeException>().having((e) => e.code, 'code', CreationScopeFailure.recordMalformed)),
    );
    expect(File(path).existsSync(), isFalse);
    final file = await CreationScopeRecord.fileFor(await CreationScopeRecord.canonicalize(path), scopeRoot: scope);
    expect(await file.readAsString(), before);
    expect(calls, isEmpty, reason: 'no new ID is stamped onto the old record');
  });

  test('ID-less record, DB file without genesis: refused recordMalformed; no receipt is written', () async {
    await writeIdlessRecord();
    final raw = await databaseFactoryFfi.openDatabase(path);
    await raw.execute('CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT NOT NULL)');
    await raw.close();
    native(() => {'status': 'present', 'installId': _idA});
    await expectLater(
      CommunityStore.open(path: path, scopeRoot: scope),
      throwsA(isA<CreationScopeException>().having((e) => e.code, 'code', CreationScopeFailure.recordMalformed)),
    );
    final check = await databaseFactoryFfi.openDatabase(path);
    addTearDown(check.close);
    final rows = await check.query('meta', where: "key IN ('creation_receipt','schema_version','db_incarnation')");
    expect(rows, isEmpty, reason: 'the genesis transaction rolled back');
  });
}
