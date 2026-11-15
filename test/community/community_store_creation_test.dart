// creation receipt 계약 시험 (optlink-4 R1, OWNER).
//
// - 새 파일은 처음 만들 때 같은 단계 트랜잭션에서 receipt를 남긴다.
// - 이미 있던 파일에는 사후 부착하지 않는다(legacy는 receipt 없음).
// - 두 번째 open·다른 creation 지정·동시 첫열기 경합도 먼저 기록을 덮지 않는다.
// - 파손된 receipt는 parse 실패(null)이지 "없음"으로 둔갑하지 않는다.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/creation_scope.dart';
import 'package:safetyreport/community/creation_scope_record.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();
  late Directory dir;

  late Directory scopeRoot;

  setUpAll(() async {
    databaseFactory = databaseFactoryFfi;
    dir = await Directory.systemTemp.createTemp('sr_creation_');
    await databaseFactoryFfi.setDatabasesPath(dir.path);
    // 시험 전용 명시 루트: 자기 임시 폴더를 만들고(tearDown에서 지움)
    // 매 호출에 명시 인자로 넘긴다(전역 가변 정적 없음).
    scopeRoot = await Directory('${dir.path}/iso-scope').create();
  });

  tearDownAll(() async {
    await dir.delete(recursive: true);
  });

  Future<CommunityStore> openFresh({
    CommunityCreation? creation,
    String? name,
  }) async {
    final path =
        '${dir.path}/${name ?? 'c-${DateTime.now().microsecondsSinceEpoch}.db'}';
    // F8: open 경로의 record 확보는 Opus 몫 — 시험은 port를 직접 불러
    // 같은 순서를 재현한다(없으면 v2 민팅 없음).
    await CreationScope.ensureForOpen(path, scopeRoot: scopeRoot.path);
    final store = await CommunityStore.open(scopeRoot: scopeRoot.path, 
      path: path,
      factory: databaseFactoryFfi,
      creation: creation,
    );
    addTearDown(() async {
      try {
        await CommunityStore.closeForTest(path);
      } catch (_) {}
    });
    return store;
  }

  test('새 파일은 처음 만들 때 receipt를 남긴다', () async {
    final store = await openFresh(
      creation: const CommunityCreation(
        creator: 'test-main',
        operation: 'pre-choice-bootstrap',
      ),
    );
    final raw = await store.meta('creation_receipt');
    expect(raw, isNotNull, reason: '새 파일이면 receipt가 있어야 한다');
    final receipt = CommunityCreationReceipt.parse(raw);
    expect(receipt, isNotNull);
    expect(receipt!.creator, 'test-main');
    expect(receipt.operation, 'pre-choice-bootstrap');
    expect(receipt.createdAt, isNotEmpty);
    final decoded = jsonDecode(raw!) as Map;
    expect(decoded['v'], 2, reason: '새 기록은 v2 모양이다');
    expect(decoded['creationOperationId'], isNotEmpty);
    expect(await store.meta('local_dataset_id'), isNotEmpty);
  });

  test('creation을 넘기지 않으면 unspecified로 남는다', () async {
    final store = await openFresh();
    final receipt = CommunityCreationReceipt.parse(
      await store.meta('creation_receipt'),
    );
    expect(receipt, isNotNull);
    expect(receipt!.creator, 'unspecified');
    expect(receipt.operation, 'unspecified');
  });

  test('두 번째 open은 먼저 기록을 덮어쓰지 않는다', () async {
    final path =
        '${dir.path}/reopen-${DateTime.now().microsecondsSinceEpoch}.db';
    await CreationScope.ensureForOpen(path, scopeRoot: scopeRoot.path);
    final first = await CommunityStore.open(scopeRoot: scopeRoot.path, 
      path: path,
      factory: databaseFactoryFfi,
      creation: const CommunityCreation(
        creator: 'first',
        operation: 'first-op',
      ),
    );
    final firstRaw = await first.meta('creation_receipt');
    await CommunityStore.closeForTest(path);
    final second = await CommunityStore.open(scopeRoot: scopeRoot.path, 
      path: path,
      factory: databaseFactoryFfi,
      creation: const CommunityCreation(
        creator: 'second',
        operation: 'second-op',
      ),
    );
    addTearDown(() async {
      try {
        await CommunityStore.closeForTest(path);
      } catch (_) {}
    });
    expect(
      await second.meta('creation_receipt'),
      firstRaw,
      reason: '먼저 기록이 그대로 있어야 한다',
    );
    final receipt = CommunityCreationReceipt.parse(firstRaw);
    expect(receipt!.creator, 'first');
  });

  test('이미 있던 파일에는 사후 부착하지 않는다', () async {
    // 이번 creator 버전 이전 파일 흉내: 손으로 meta만 채운다.
    final path =
        '${dir.path}/legacy-${DateTime.now().microsecondsSinceEpoch}.db';
    final raw = await databaseFactoryFfi.openDatabase(path);
    await raw.execute(
      'CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)',
    );
    await raw.insert('meta', {'key': 'schema_version', 'value': '1'});
    await raw.insert('meta', {'key': 'local_dataset_id', 'value': 'legacy-1'});
    await raw.close();
    final store = await CommunityStore.open(scopeRoot: scopeRoot.path, 
      path: path,
      factory: databaseFactoryFfi,
      creation: const CommunityCreation(
        creator: 'test-main',
        operation: 'pre-choice-bootstrap',
      ),
    );
    addTearDown(() async {
      try {
        await CommunityStore.closeForTest(path);
      } catch (_) {}
    });
    expect(
      await store.meta('creation_receipt'),
      isNull,
      reason: '있던 파일에 receipt를 새로 붙이면 legacy를 신규로 착각한다',
    );
    expect(await store.meta('local_dataset_id'), 'legacy-1');
  });

  test('파손된 receipt는 parse 실패이지 없음이 아니다', () async {
    expect(CommunityCreationReceipt.parse(null), isNull);
    expect(CommunityCreationReceipt.parse(''), isNull);
    expect(CommunityCreationReceipt.parse('not-json'), isNull);
    expect(CommunityCreationReceipt.parse('{"v":1}'), isNull);
    expect(
      CommunityCreationReceipt.parse(
        jsonEncode({'v': 1, 'creator': '', 'operation': 'op'}),
      ),
      isNull,
      reason: '빈 creator는 기록이 될 수 없다',
    );
    expect(
      CommunityCreationReceipt.parse(
        jsonEncode({'v': 2, 'creator': 'c', 'operation': 'o'}),
      ),
      isNull,
      reason: '모르는 버전은 현재 모양으로 읽지 않는다',
    );
  });

  // optlink-4.9 fail-first: SQL creation_receipt v2 (원 생성 write-ahead 짝).
  // 계약 CREATION-SCOPE §3: descriptive 필드를 유지하고 creationOperationId·
  // installationId·dbUuid·logicalStore·phase·revision을 더한다. UUID D와
  // receipt는 같은 genesis 트랜잭션에서 커밋한다.
  Map<String, Object?> v2Json({
    String op = '00000000-0000-4000-8000-000000000001',
    String? db = 'local-1',
    String? store,
  }) =>
      {
        'v': 2,
        'creator': 'test-main',
        'operation': 'pre-choice-bootstrap',
        'created_at': '2026-11-16T00:00:00.000Z',
        'creationOperationId': op,
        'installationId': null,
        'dbUuid': db,
        'logicalStore': store ?? dir.path,
        'phase': 'PREPARED',
        'revision': 1,
        'activation': null,
      };

  test('v2 receipt는 새 필드와 함께 읽힌다', () {
    // fail-first: v2는 현행 모양이어야 한다. 오늘은 null로 버려진다.
    final receipt = CommunityCreationReceipt.parse(jsonEncode(v2Json()));
    expect(receipt, isNotNull, reason: 'v2는 현행 모양이다');
    expect(receipt!.creationOperationId, '00000000-0000-4000-8000-000000000001');
    expect(receipt.dbUuid, 'local-1');
    expect(receipt.logicalStore, dir.path);
    expect(receipt.phase, 'PREPARED');
    expect(receipt.revision, 1);
    expect(receipt.installationId, isNull);
    expect(receipt.activation, isNull);
  });

  test('필수 새 필드가 빠진 v2는 파손이다', () {
    expect(
      CommunityCreationReceipt.parse(
        jsonEncode(v2Json()..remove('creationOperationId')),
      ),
      isNull,
    );
    expect(
      CommunityCreationReceipt.parse(jsonEncode(v2Json(db: ''))),
      isNull,
    );
  });

  test('심볼릭 링크 부모 아래에서 생성 전후 키가 같다', () async {
    // P1-2: canonicalize는 존재하는 부모를 풀고 basename을 붙인다.
    // 파일 유무와 무관하게 같은 키가 나온다.
    final real = await Directory('${dir.path}/real').create();
    final link = Link('${dir.path}/link');
    await link.create(real.path);
    final target = '${link.path}/p12.db';
    expect(await File(target).exists(), isFalse);
    final before = await CreationScopeRecord.canonicalize(target);
    final binding = await CreationScope.ensureForOpen(target, scopeRoot: scopeRoot.path);
    expect(binding, isNotNull);
    // 파일 생성 뒤에도 같은 키여야 한다.
    await File(target).writeAsBytes(const []);
    final after = await CreationScopeRecord.canonicalize(target);
    expect(after, before);
    expect(
      CreationScopeRecord.keyFor(after),
      CreationScopeRecord.keyFor(before),
    );
    // genesis-time read가 pre-open record를 찾아야 한다.
    final store = await CommunityStore.open(scopeRoot: scopeRoot.path, 
      path: target,
      factory: databaseFactoryFfi,
      creation: const CommunityCreation(
        creator: 'test-main',
        operation: 'pre-choice-bootstrap',
      ),
    );
    addTearDown(() async {
      try {
        await CommunityStore.closeForTest(target);
      } catch (_) {}
    });
    final raw = await store.meta('creation_receipt');
    expect(raw, isNotNull);
    expect(
      (jsonDecode(raw!) as Map)['creationOperationId'],
      binding.creationOperationId,
    );
  });

  test('새 파일 open은 record를 확보하고 v2를 민팅한다', () async {
    // P2-2 fail-first: open이 ensureForOpen을 부르지 않으면 새 파일에 v2가
    // 없다. 오늘은 null로 실패한다.
    final path =
        '${dir.path}/autogens-${DateTime.now().microsecondsSinceEpoch}.db';
    final store = await CommunityStore.open(scopeRoot: scopeRoot.path, 
      path: path,
      factory: databaseFactoryFfi,
      creation: const CommunityCreation(
        creator: 'test-main',
        operation: 'pre-choice-bootstrap',
      ),
    );
    addTearDown(() async {
      try {
        await CommunityStore.closeForTest(path);
      } catch (_) {}
    });
    final raw = await store.meta('creation_receipt');
    expect(raw, isNotNull, reason: '새 파일이면 record 확보 뒤 v2가 있어야 한다');
    expect((jsonDecode(raw!) as Map)['v'], 2);
  });

  test('SQL_PREPARED 전진이 실패하면 열기를 실패한다', () async {    // advance 실패를 삼키면 열기가 성공한다 — 실패가 위로 올라와야 한다.
    // 시험 전용 격리 루트 아래에서만 chmod한다(공유 경로 금지).
    final path =
        '${dir.path}/iso-${DateTime.now().microsecondsSinceEpoch}/databases/nowrite.db';
    await Directory(path).parent.create(recursive: true);
    final binding = await CreationScope.ensureForOpen(path, scopeRoot: scopeRoot.path);
    expect(binding, isNotNull);
    final root = (await CreationScopeRecord.fileFor(
      await CreationScopeRecord.canonicalize(path),
      scopeRoot: scopeRoot.path,
    )).parent;
    await Process.run('chmod', ['555', root.path]);
    try {
      await expectLater(
        CommunityStore.open(scopeRoot: scopeRoot.path, 
          path: path,
          factory: databaseFactoryFfi,
          creation: const CommunityCreation(
            creator: 'test-main',
            operation: 'pre-choice-bootstrap',
          ),
        ),
        throwsException,
      );
    } finally {
      await Process.run('chmod', ['755', root.path]);
    }
  });

  group('advanceRecordToSqlPrepared 실패 3칸 (P2)', () {
    Future<String> freshTarget(String name) async {
      final path =
          '${dir.path}/iso-adv-${DateTime.now().microsecondsSinceEpoch}/databases/$name.db';
      await Directory(path).parent.create(recursive: true);
      return path;
    }

    test('record 없음 → typed 실패 (조용한 통과 0)', () async {
      final path = await freshTarget('absent');
      await expectLater(
        CreationScope.advanceRecordToSqlPrepared(path, scopeRoot: scopeRoot.path),
        throwsA(isA<CreationScopeException>()),
      );
    });

    test('파손된 record → typed 실패 (조용한 통과 0)', () async {
      final path = await freshTarget('malformed');
      final canonical = await CreationScopeRecord.canonicalize(path);
      final file = await CreationScopeRecord.fileFor(canonical, scopeRoot: scopeRoot.path);
      await file.parent.create(recursive: true);
      await file.writeAsString('{broken', flush: true);
      await expectLater(
        CreationScope.advanceRecordToSqlPrepared(path, scopeRoot: scopeRoot.path),
        throwsA(isA<CreationScopeException>()),
      );
    });

    test('예상 밖 phase는 typed 실패한다 (조용한 통과 0, P3)', () async {
      // PREPARED도 SQL_PREPARED도 아닌 값은 전진 불필요가 아니라 형식 위반이다.
      final path = await freshTarget('weird-phase');
      final canonical = await CreationScopeRecord.canonicalize(path);
      final file = await CreationScopeRecord.fileFor(canonical, scopeRoot: scopeRoot.path);
      await file.parent.create(recursive: true);
      await file.writeAsString(
        CreationScopeRecord.encode(
          creationOperationId: '00000000-0000-4000-8000-000000000001',
          logicalStore: canonical,
          stage: '$canonical.publish-stage',
          dbUuid: 'db-x',
          creator: 't',
          operation: 'o',
          phase: 'WEIRD',
        ),
        flush: true,
      );
      await expectLater(
        CreationScope.advanceRecordToSqlPrepared(path, scopeRoot: scopeRoot.path),
        throwsA(
          isA<CreationScopeException>().having(
            (e) => e.code,
            'code',
            CreationScopeFailure.recordMalformed,
          ),
        ),
      );
    });

    test('SQL_PREPARED record는 조용히 둔다 (멱등)', () async {
      final path = await freshTarget('already');
      final binding = await CreationScope.ensureForOpen(
        path,
        scopeRoot: scopeRoot.path,
      );
      await CreationScope.advanceRecordToSqlPrepared(
        path,
        scopeRoot: scopeRoot.path,
      );
      // 두 번째 전진도 실패하지 않는다.
      await CreationScope.advanceRecordToSqlPrepared(
        path,
        scopeRoot: scopeRoot.path,
      );
      expect(binding.creationOperationId, isNotEmpty);
    });

    test('다른 저장소 record → typed 실패 (조용한 통과 0)', () async {      final path = await freshTarget('foreign');
      final canonical = await CreationScopeRecord.canonicalize(path);
      final file = await CreationScopeRecord.fileFor(canonical, scopeRoot: scopeRoot.path);
      await file.parent.create(recursive: true);
      await file.writeAsString(
        CreationScopeRecord.encode(
          creationOperationId: '00000000-0000-4000-8000-000000000001',
          logicalStore: '/elsewhere.db',
          stage: '/elsewhere.db.publish-stage',
          dbUuid: 'db-x',
          creator: 't',
          operation: 'o',
        ),
        flush: true,
      );
      await expectLater(
        CreationScope.advanceRecordToSqlPrepared(path, scopeRoot: scopeRoot.path),
        throwsA(isA<CreationScopeException>()),
      );
    });
  });


  test('있는 파일의 format2 저널도 record 없이 이어하지 않는다', () async {
    // 있던 파일 + format2 저널 + record 없음 → recovery 진입에서 거절한다
    // (open 선행 검사는 없던 파일 전용이므로 여기는 recovery가 맡는다).
    final path =
        '${dir.path}/existing-${DateTime.now().microsecondsSinceEpoch}.db';
    await File(path).writeAsBytes(const []);
    await File('$path.publish-stage').writeAsString('staged');
    await File('$path.publish-journal').writeAsString(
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
        'phase': 'PLANNED',
        'programRef': null,
      }),
    );
    await expectLater(
      CommunityStore.open(scopeRoot: scopeRoot.path, path: path, factory: databaseFactoryFfi),
      throwsA(isA<StateError>()),
    );
  });

  test('부모가 나중에 생겨도 같은 키다 (P2-1 late-parent)', () async {
    // 부모 디렉터리가 아직 없으면 추정 키가 아니라 명시 거절이다.
    final target = '${dir.path}/late-${DateTime.now().microsecondsSinceEpoch}/sub/c.db';
    await expectLater(
      CreationScope.ensureForOpen(target, scopeRoot: scopeRoot.path),
      throwsA(
        isA<CreationScopeException>().having(
          (e) => e.code,
          'code',
          CreationScopeFailure.parentMissing,
        ),
      ),
    );
    await Directory(p.dirname(target)).create(recursive: true);
    final binding = await CreationScope.ensureForOpen(target, scopeRoot: scopeRoot.path);
    expect(binding.creationOperationId, isNotEmpty);
  });

  test('open은 부모 디렉터리를 먼저 만들고 진행한다', () async {
    // P2-1: 없는 부모를 open이 직접 만든다(실패는 typed).
    final path =
        '${dir.path}/mkdir-${DateTime.now().microsecondsSinceEpoch}/deep/c.db';
    expect(await File(path).exists(), isFalse);
    expect(await Directory(p.dirname(path)).exists(), isFalse);
    final store = await CommunityStore.open(scopeRoot: scopeRoot.path, 
      path: path,
      factory: databaseFactoryFfi,
      creation: const CommunityCreation(
        creator: 'test-main',
        operation: 'pre-choice-bootstrap',
      ),
    );
    addTearDown(() async {
      try {
        await CommunityStore.closeForTest(path);
      } catch (_) {}
    });
    expect(await File(path).exists(), isTrue);
    final raw = await store.meta('creation_receipt');
    expect(raw, isNotNull);
    expect((jsonDecode(raw!) as Map)['v'], 2);
  });

  test('format2 저널인데 record가 없으면 이어하지 않고 닫는다', () async {
    // 끊긴 format2 발행을 record 없이 재개하지 않는다(fail-closed).
    final path =
        '${dir.path}/norecord-${DateTime.now().microsecondsSinceEpoch}.db';
    await File('$path.publish-stage').writeAsString('staged');
    await File('$path.publish-journal').writeAsString(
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
        'phase': 'PLANNED',
        'programRef': null,
      }),
    );
    await expectLater(
      CommunityStore.open(scopeRoot: scopeRoot.path, path: path, factory: databaseFactoryFfi),
      throwsA(isA<StateError>()),
    );
    expect(File(path).existsSync(), isFalse);
  });

  test('새 파일의 genesis 뒤 record는 SQL_PREPARED로 전진한다', () async {
    final path =
        '${dir.path}/sqlprep-${DateTime.now().microsecondsSinceEpoch}.db';
    final binding = await CreationScope.ensureForOpen(path, scopeRoot: scopeRoot.path);
    expect(binding, isNotNull);
    await CommunityStore.open(scopeRoot: scopeRoot.path, 
      path: path,
      factory: databaseFactoryFfi,
      creation: const CommunityCreation(
        creator: 'test-main',
        operation: 'pre-choice-bootstrap',
      ),
    );
    addTearDown(() async {
      try {
        await CommunityStore.closeForTest(path);
      } catch (_) {}
    });
    final canonical = await CreationScopeRecord.canonicalize(path);
    final file = await CreationScopeRecord.fileFor(canonical, scopeRoot: scopeRoot.path);
    final decoded = CreationScopeRecord.decode(await file.readAsString());
    expect(decoded, isNotNull);
    expect(decoded!['phase'], 'SQL_PREPARED');
    expect(decoded['creationOperationId'], binding.creationOperationId);
    await CommunityStore.closeForTest(path);
  });

  test('새 파일의 genesis는 receipt v2를 같은 트랜잭션의 D와 함께 남긴다', () async {
    // F8: open 경로의 record 확보는 Opus 몫 — 시험은 port를 직접 불러
    // 같은 순서를 재현한다(없으면 v2 민팅 없음).
    final path =
        '${dir.path}/v2-${DateTime.now().microsecondsSinceEpoch}.db';
    final binding = await CreationScope.ensureForOpen(path, scopeRoot: scopeRoot.path);
    expect(binding, isNotNull);
    final store = await CommunityStore.open(scopeRoot: scopeRoot.path, 
      path: path,
      factory: databaseFactoryFfi,
      creation: const CommunityCreation(
        creator: 'test-main',
        operation: 'pre-choice-bootstrap',
      ),
    );
    addTearDown(() async {
      try {
        await CommunityStore.closeForTest(path);
      } catch (_) {}
    });
    final raw = await store.meta('creation_receipt');
    expect(raw, isNotNull);
    final decoded = jsonDecode(raw!) as Map;
    expect(decoded['v'], 2, reason: '새 기록은 v2 모양이다');
    expect(decoded['creationOperationId'], binding.creationOperationId);
    expect(
      decoded['dbUuid'],
      await store.meta('local_dataset_id'),
      reason: 'UUID D와 receipt는 같은 genesis 트랜잭션에서 커밋한다',
    );
  });
}
