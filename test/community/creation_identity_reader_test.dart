import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/bootstrap_first_bind.dart';
import 'package:safetyreport/community/creation_identity_reader.dart';
import 'package:safetyreport/community/creation_scope.dart';
import 'package:safetyreport/community/creation_scope_record.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _op = '00000000-0000-4000-8000-000000000001';
const _db = '00000000-0000-4000-8000-000000000002';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;

  late Directory scopeRoot;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dir = await Directory.systemTemp.createTemp('sr_identity_');
    await databaseFactory.setDatabasesPath(dir.path);
    // 시험 전용 명시 루트: 공유 경로를 쓰지 않는다.
    scopeRoot = await Directory('${dir.path}/iso-scope').create();
    CreationScopeRoots.debugRootOverride = scopeRoot.path;
  });

  tearDownAll(() async {
    CreationScopeRoots.debugRootOverride = null;
    CreationScopeRoots.debugReset();
    await dir.delete(recursive: true);
  });

  /// 시험 전용 격리 루트 아래 community DB 경로 (공유 경로 금지).
  Future<String> freshTarget(String name) async {
    final path = '${dir.path}/iso/$name/databases/community.db';
    await Directory(path).parent.create(recursive: true);
    return path;
  }

  Future<void> seedDb(String path, {Map<String, Object?>? receipt}) async {
    final db = await openDatabase(path, singleInstance: false);
    try {
      await db.execute(
        'CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)',
      );
      await db.insert('meta', {'key': 'local_dataset_id', 'value': _db});
      if (receipt != null) {
        await db.insert('meta', {
          'key': 'creation_receipt',
          'value': jsonEncode(receipt),
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
    } finally {
      await db.close();
    }
  }

  Map<String, Object?> v2Receipt(String target, {String op = _op, String? db}) => {
    'v': 2,
    'creator': 't',
    'operation': 'o',
    'created_at': '2026-11-16T00:00:00.000Z',
    'creationOperationId': op,
    'installationId': null,
    'dbUuid': db ?? _db,
    'logicalStore': target,
    'phase': 'PREPARED',
    'revision': 1,
    'activation': null,
  };

  test('일치하는 record+receipt v2는 present다', () async {
    final path = await freshTarget('present');
    final binding = await CreationScope.ensureForOpen(path);
    await seedDb(path, receipt: v2Receipt(path, op: binding.creationOperationId, db: binding.dbUuid));
    final found = await FileCreationIdentityReader(logicalStore: path).readCurrent();
    expect(found, isA<CreationIdentityPresent>());
    final present = found as CreationIdentityPresent;
    expect(present.creationOperationId, binding.creationOperationId);
    expect(present.dbUuid, binding.dbUuid);
    expect(present.logicalStore, isNotEmpty);
  });

  test('record가 없으면 absent다 (legacy 판정과 섞지 않음)', () async {
    // v2 영수증 + 발행 기록이 있어도 record 자체가 없으면 Absent다.
    final path = await freshTarget('norerecord');
    await seedDb(path, receipt: v2Receipt(path));
    final journal = File('$path.publish-journal');
    await journal.writeAsString(
      jsonEncode({
        'format': 2,
        'op': 'op-1',
        'stage': '$path.publish-stage',
        'target': path,
        'dev': 11,
        'ino': 22,
        'hash': 'c' * 64,
        'epoch': 3,
        'strategy': 'link_then_unlink',
        'phase': 'PUBLISHED',
        'programRef': null,
      }),
    );
    final found = await FileCreationIdentityReader(logicalStore: path).readCurrent();
    expect(found, isA<CreationIdentityAbsent>());
  });

  test('record를 읽지 못하면 unreadable이다', () async {
    final path = await freshTarget('unreadable');
    final canonical = await CreationScopeRecord.canonicalize(path);
    final root = (await CreationScopeRecord.fileFor(canonical)).parent;
    await root.create(recursive: true);
    await Process.run('chmod', ['000', root.path]);
    try {
      final found =
          await FileCreationIdentityReader(logicalStore: path).readCurrent();
      expect(found, isA<CreationIdentityUnreadable>());
    } finally {
      await Process.run('chmod', ['755', root.path]);
    }
  });

  test('파손된 record·위조 바인딩은 malformed다', () async {
    // 파손된 record.
    final broken = await freshTarget('broken');
    {
      final canonical = await CreationScopeRecord.canonicalize(broken);
      final file = await CreationScopeRecord.fileFor(canonical);
      await file.parent.create(recursive: true);
      await file.writeAsString('{broken', flush: true);
    }
    expect(
      await FileCreationIdentityReader(logicalStore: broken).readCurrent(),
      isA<CreationIdentityMalformed>(),
    );
    // 다른 저장소의 record.
    final foreign = await freshTarget('foreign');
    {
      final canonical = await CreationScopeRecord.canonicalize(foreign);
      final file = await CreationScopeRecord.fileFor(canonical);
      await file.parent.create(recursive: true);
      await file.writeAsString(
        CreationScopeRecord.encode(
          creationOperationId: _op,
          logicalStore: '/elsewhere.db',
          stage: '/elsewhere.db.publish-stage',
          dbUuid: _db,
          creator: 't',
          operation: 'o',
        ),
        flush: true,
      );
    }
    expect(
      await FileCreationIdentityReader(logicalStore: foreign).readCurrent(),
      isA<CreationIdentityMalformed>(),
    );
    // record와 receipt 불일치.
    final mismatch = await freshTarget('mismatch');
    await CreationScope.ensureForOpen(mismatch);
    await seedDb(mismatch, receipt: v2Receipt(mismatch, op: 'other-op'));
    expect(
      await FileCreationIdentityReader(logicalStore: mismatch).readCurrent(),
      isA<CreationIdentityMalformed>(),
    );
  });
}
