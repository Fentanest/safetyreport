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
import 'package:safetyreport/community/creation_activation_port.dart';
import 'package:safetyreport/community/creation_scope.dart';
import 'package:safetyreport/community/creation_scope_record.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/control_v2_test_native.dart';

late Map<String, Object?> neverBoundStatus;

void main() {
  sqfliteFfiInit();
  late Directory dir;

  late Directory scopeRoot;

  setUpAll(() async {
    final native = ControlV2TestNative()..boundDbUuid = null;
    neverBoundStatus = (await native.invoke('status', {'protocol': 2}))!
        .cast<String, Object?>();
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

    test('전이마다 revision이 1씩 오른다 (P2-3)', () async {
      final path = await freshTarget('revstep');
      final binding = await CreationScope.ensureForOpen(
        path,
        scopeRoot: scopeRoot.path,
      );
      Future<int> rev() async {
        final canonical = await CreationScopeRecord.canonicalize(path);
        final file = await CreationScopeRecord.fileFor(
          canonical,
          scopeRoot: scopeRoot.path,
        );
        return CreationScopeRecord.decode(await file.readAsString())!['revision'] as int;
      }

      expect(await rev(), 1);
      await CreationScope.advanceRecordToSqlPrepared(
        path,
        scopeRoot: scopeRoot.path,
      );
      expect(await rev(), 2);
      expect(binding.creationOperationId, isNotEmpty);
      await CreationScope.markRecordPublished(path, scopeRoot: scopeRoot.path);
      expect(await rev(), 3);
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

  group('CS02 stage-create 절단 (계약 §5:193)', () {
    test('끊긴 첫 생성은 다음 open이 같은 genesis로 이어간다', () async {
      // 새 설치 도중 끊김: record는 PREPARED로 남고 DB 파일은 없다.
      final path =
          '${dir.path}/cs02-${DateTime.now().microsecondsSinceEpoch}.db';
      await Directory(path).parent.create(recursive: true);
      final first = await CreationScope.ensureForOpen(
        path,
        scopeRoot: scopeRoot.path,
      );
      expect(await File(path).exists(), isFalse);
      final canonical = await CreationScopeRecord.canonicalize(path);
      final recordFile = await CreationScopeRecord.fileFor(
        canonical,
        scopeRoot: scopeRoot.path,
      );
      final before =
          CreationScopeRecord.decode(await recordFile.readAsString());
      expect(before!['phase'], 'PREPARED');
      // 다음 open이 같은 genesis를 이어 간다(새 op를 민팅하지 않는다).
      final store = await CommunityStore.open(
        scopeRoot: scopeRoot.path,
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
      final receipt = CommunityCreationReceipt.parse(raw);
      expect(receipt, isNotNull);
      expect(
        receipt!.creationOperationId,
        first.creationOperationId,
        reason: '끊긴 genesis를 이어가야지 새 op를 만들면 안 된다',
      );
      expect(receipt.dbUuid, first.dbUuid);
      expect(receipt.logicalStore, canonical);
      final after =
          CreationScopeRecord.decode(await recordFile.readAsString());
      expect(after!['phase'], 'PUBLISHED');
      expect(after['creationOperationId'], first.creationOperationId);
    });

    test('이어진 genesis는 다시 열어도 같은 op다 (영구 회귀 없음)', () async {
      final path =
          '${dir.path}/cs02-stable-${DateTime.now().microsecondsSinceEpoch}.db';
      await Directory(path).parent.create(recursive: true);
      final first = await CreationScope.ensureForOpen(
        path,
        scopeRoot: scopeRoot.path,
      );
      Future<String?> openOp() async {
        final store = await CommunityStore.open(
          scopeRoot: scopeRoot.path,
          path: path,
          factory: databaseFactoryFfi,
          creation: const CommunityCreation(
            creator: 'test-main',
            operation: 'pre-choice-bootstrap',
          ),
        );
        try {
          final raw = await store.meta('creation_receipt');
          return CommunityCreationReceipt.parse(raw!)?.creationOperationId;
        } finally {
          await CommunityStore.closeForTest(path);
        }
      }

      expect(await openOp(), first.creationOperationId);
      expect(await openOp(), first.creationOperationId);
      final canonical = await CreationScopeRecord.canonicalize(path);
      final recordFile = await CreationScopeRecord.fileFor(
        canonical,
        scopeRoot: scopeRoot.path,
      );
      final record =
          CreationScopeRecord.decode(await recordFile.readAsString());
      expect(record!['creationOperationId'], first.creationOperationId);
    });
  });

    Future<String> freshDb(String name) async {
      final path =
          '${dir.path}/pub-$name-${DateTime.now().microsecondsSinceEpoch}.db';
      await Directory(path).parent.create(recursive: true);
      return path;
    }

    Map<String, Object?> v2ReceiptFor(
      String target, {
      required String op,
      String? db,
    }) => {
      'v': 2,
      'creator': 'test-main',
      'operation': 'pre-choice-bootstrap',
      'created_at': '2026-11-16T00:00:00.000Z',
      'creationOperationId': op,
      'installationId': null,
      'dbUuid': db ?? '00000000-0000-4000-8000-000000000002',
      'logicalStore': target,
      'phase': 'PREPARED',
      'revision': 1,
      'activation': null,
    };

    // A binding is built only from an original native status observation (CONTROL
    // NeverBoundLedgerBinding.fromNativeStatus validates observationReply).
    NeverBoundLedgerBinding ledgerBinding(String op, String db) =>
        NeverBoundLedgerBinding.fromNativeStatus(
          neverBoundStatus,
          creationOperationId: op,
          dbUuid: db,
        );

    Future<Map<String, Object?>> readRecord(String target) async {
      final canonical = await CreationScopeRecord.canonicalize(target);
      final file = await CreationScopeRecord.fileFor(
        canonical,
        scopeRoot: scopeRoot.path,
      );
      return CreationScopeRecord.decode(await file.readAsString())!;
    }

    Future<List<String>> captureDeferredLines(
      Future<void> Function() body,
    ) async {
      final lines = <String>[];
      RuntimeDiagnostics.sink = lines.add;
      try {
        await body();
      } finally {
        RuntimeDiagnostics.sink = null;
      }
      return lines.where((l) => l.contains('publish_deferred')).toList();
    }

  group('게시 PUBLISHED (release-blocking)', () {
    test('새 설치 open은 record를 PUBLISHED까지 올린다', () async {
      final path = await freshDb('fresh');
      await CommunityStore.open(
        scopeRoot: scopeRoot.path,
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
      final file = await CreationScopeRecord.fileFor(
        canonical,
        scopeRoot: scopeRoot.path,
      );
      final decoded = CreationScopeRecord.decode(await file.readAsString());
      expect(decoded!['phase'], 'PUBLISHED');
    });

    test('게시된 record는 관측이 published고 pin이 열린다', () async {
      final path = await freshDb('observe');
      final store = await CommunityStore.open(
        scopeRoot: scopeRoot.path,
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
      expect(await store.meta('creation_receipt'), isNotNull);
      final record = await readRecord(path);
      final guard = await FileCreationActivationPort(
        scopeRoot: scopeRoot.path,
      ).acquire(logicalStore: path, controlBootstrap: 'test');
      try {
        final seen = await guard.observe();
        expect(seen.phase, CreationRecordPhase.published);
        // 게시 gate가 열린다: creation_not_published가 아니다.
        final pinned = await guard.pinActivating(
          ledgerBinding(
            record['creationOperationId'] as String,
            record['dbUuid'] as String,
          ),
        );
        expect(pinned.phase, CreationRecordPhase.activating);
        // ACTIVATING 전이도 revision을 올린다(단조).
        final afterPin = await readRecord(path);
        expect(afterPin['revision'], (record['revision'] as int) + 1);
      } finally {
        await guard.release();
      }
    });

    test('SQL_PREPARED에서 끊기면 다음 open이 게시까지 이어간다', () async {
      // advance와 게시 사이 절단: record SQL_PREPARED + v2 영수증, 게시 안 됨.
      final path = await freshDb('cut');
      final binding = await CreationScope.ensureForOpen(
        path,
        scopeRoot: scopeRoot.path,
      );
      final db = await openDatabase(path, singleInstance: false);
      try {
        await db.execute(
          'CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)',
        );
        await db.insert('meta', {'key': 'local_dataset_id', 'value': 'x'});
        await db.insert('meta', {
          'key': 'creation_receipt',
          'value': jsonEncode(v2ReceiptFor(
            path,
            op: binding.creationOperationId,
            db: binding.dbUuid,
          )),
        });
      } finally {
        await db.close();
      }
      await CreationScope.advanceRecordToSqlPrepared(
        path,
        scopeRoot: scopeRoot.path,
      );
      final store = await CommunityStore.open(
        scopeRoot: scopeRoot.path,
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
      expect(await store.meta('creation_receipt'), isNotNull);
      final canonical = await CreationScopeRecord.canonicalize(path);
      final file = await CreationScopeRecord.fileFor(
        canonical,
        scopeRoot: scopeRoot.path,
      );
      final decoded = CreationScopeRecord.decode(await file.readAsString());
      expect(decoded!['phase'], 'PUBLISHED');
      expect(decoded['creationOperationId'], binding.creationOperationId);
    });

    test('위조 바인딩은 게시하지 않고 열기는 살린다 (fail-closed)', () async {
      final path = await freshDb('foreign');
      await CreationScope.ensureForOpen(path, scopeRoot: scopeRoot.path);
      final db = await openDatabase(path, singleInstance: false);
      try {
        await db.execute(
          'CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)',
        );
        await db.insert('meta', {'key': 'local_dataset_id', 'value': 'x'});
        await db.insert('meta', {
          'key': 'creation_receipt',
          'value': jsonEncode(v2ReceiptFor(path, op: 'other-op')),
        });
      } finally {
        await db.close();
      }
      await CreationScope.advanceRecordToSqlPrepared(
        path,
        scopeRoot: scopeRoot.path,
      );
      await CommunityStore.open(
        scopeRoot: scopeRoot.path,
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
      final file = await CreationScopeRecord.fileFor(
        canonical,
        scopeRoot: scopeRoot.path,
      );
      final decoded = CreationScopeRecord.decode(await file.readAsString());
      // 게시하지 않는다 — 활성화 gate는 계속 닫힌다.
      expect(decoded!['phase'], 'SQL_PREPARED');
      final record = await readRecord(path);
      final guard = await FileCreationActivationPort(
        scopeRoot: scopeRoot.path,
      ).acquire(logicalStore: path, controlBootstrap: 'test');
      try {
        expect(await guard.observe(), isNotNull);
        await expectLater(
          guard.pinActivating(
            ledgerBinding(
              record['creationOperationId'] as String,
              record['dbUuid'] as String,
            ),
          ),
          throwsA(isA<CreationActivationRefused>()),
        );
      } finally {
        await guard.release();
      }
    });
  });

  group('게시 보류와 루트 실패 (P2-1)', () {
    test('기존 DB는 루트 없이도 열린다 + 게시 보류 진단이 남는다', () async {
      // scopeRoot로 한 번 열어 record까지 만든 뒤 닫는다.
      final path =
          '${dir.path}/defer-${DateTime.now().microsecondsSinceEpoch}.db';
      await Directory(path).parent.create(recursive: true);
      final store = await CommunityStore.open(
        scopeRoot: scopeRoot.path,
        path: path,
        factory: databaseFactoryFfi,
        creation: const CommunityCreation(
          creator: 'test-main',
          operation: 'pre-choice-bootstrap',
        ),
      );
      try {
        expect(await store.meta('creation_receipt'), isNotNull);
      } finally {
        await CommunityStore.closeForTest(path);
      }
      // scopeRoot 없이 다시 열면 열린다(게시만 보류).
      final deferred = await captureDeferredLines(() async {
        final reopened = await CommunityStore.open(
          path: path,
          factory: databaseFactoryFfi,
        );
        try {
          expect(await reopened.meta('creation_receipt'), isNotNull);
        } finally {
          await CommunityStore.closeForTest(path);
        }
      });
      expect(deferred, isNotEmpty);
      expect(deferred.single, contains('rootUnavailable'));
    });

    test('새 설치는 루트 없이 typed로 거절된다', () async {
      final path =
          '${dir.path}/nodefer-${DateTime.now().microsecondsSinceEpoch}.db';
      await Directory(path).parent.create(recursive: true);
      await expectLater(
        CommunityStore.open(path: path, factory: databaseFactoryFfi),
        throwsA(isA<CreationScopeException>()),
      );
      expect(File(path).existsSync(), isFalse);
    });

    test('게시 완료는 루트 실패를 던지지 않고 미룬다 (단 Mint는 엄격)', () async {
      final path =
          '${dir.path}/unit-${DateTime.now().microsecondsSinceEpoch}.db';
      await Directory(path).parent.create(recursive: true);
      // 비-민팅: 일시 실패(루트 미해결) → deferred(던지지 않음).
      final nonMint = await CreationScope.completeRecordPublication(
        path,
        binding: const ReceiptBindingTransient(
          CreationScopeException(
            CreationScopeFailure.rootUnavailable,
            'test-no-root',
          ),
        ),
        minted: false,
      );
      expect(nonMint, isA<PublicationDeferred>());
      expect(
        (nonMint as PublicationDeferred).cause.code,
        CreationScopeFailure.rootUnavailable,
      );
      // 비-민팅: 불일치는 조용 스킵(루트를 건드리지 않는다).
      final skipped = await CreationScope.completeRecordPublication(
        path,
        binding: const ReceiptBindingMismatched(
          CreationScopeFailure.recordMalformed,
        ),
        minted: false,
      );
      expect(skipped, isA<PublicationSkipped>());
      // 민팅: 일시 실패도 typed 그대로 던진다.
      await expectLater(
        CreationScope.completeRecordPublication(
          path,
          binding: const ReceiptBindingTransient(
            CreationScopeException(
              CreationScopeFailure.rootUnavailable,
              'test-no-root',
            ),
          ),
          minted: true,
        ),
        throwsA(isA<CreationScopeException>()),
      );
    });
  });

  group('게시 단계 직접 단언 (P2-2 Pd)', () {
    Future<File> seedRecord(
      String path, {
      required String phase,
      required int revision,
    }) async {
      final canonical = await CreationScopeRecord.canonicalize(path);
      final file = await CreationScopeRecord.fileFor(
        canonical,
        scopeRoot: scopeRoot.path,
      );
      await file.parent.create(recursive: true);
      await file.writeAsString(
        CreationScopeRecord.encode(
          creationOperationId: '00000000-0000-4000-8000-000000000001',
          logicalStore: canonical,
          stage: '$canonical.publish-stage',
          dbUuid: 'db-x',
          creator: 't',
          operation: 'o',
          revision: revision,
          phase: phase,
        ),
        flush: true,
      );
      return file;
    }

    test('SQL_PREPARED는 PUBLISHED로 확정되고 revision이 오른다', () async {
      final path =
          '${dir.path}/mark-${DateTime.now().microsecondsSinceEpoch}.db';
      await Directory(path).parent.create(recursive: true);
      final file = await seedRecord(path, phase: 'SQL_PREPARED', revision: 7);
      await CreationScope.markRecordPublished(
        path,
        scopeRoot: scopeRoot.path,
      );
      final decoded = CreationScopeRecord.decode(await file.readAsString());
      expect(decoded!['phase'], 'PUBLISHED');
      expect(decoded['revision'], 8);
    });

    test('SQL_PREPARED가 아니면 typed로 거절한다', () async {
      for (final phase in ['PREPARED', 'WEIRD']) {
        final path =
            '${dir.path}/mark-no-$phase-${DateTime.now().microsecondsSinceEpoch}.db';
        await Directory(path).parent.create(recursive: true);
        await seedRecord(path, phase: phase, revision: 3);
        await expectLater(
          CreationScope.markRecordPublished(path, scopeRoot: scopeRoot.path),
          throwsA(isA<CreationScopeException>()),
          reason: phase,
        );
      }
    });
  });

  group('게시 이어감과 잔재 (P2-2)', () {
    test('영수증 커밋 뒤 advance 전 절단도 다음 open이 이어간다', () async {
      // record PREPARED + 검증 v2 영수증, advance 미실행 상태.
      final path =
          '${dir.path}/cut-advance-${DateTime.now().microsecondsSinceEpoch}.db';
      await Directory(path).parent.create(recursive: true);
      final binding = await CreationScope.ensureForOpen(
        path,
        scopeRoot: scopeRoot.path,
      );
      final db = await openDatabase(path, singleInstance: false);
      try {
        await db.execute(
          'CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)',
        );
        await db.insert('meta', {'key': 'local_dataset_id', 'value': 'x'});
        await db.insert('meta', {
          'key': 'creation_receipt',
          'value': jsonEncode(v2ReceiptFor(
            path,
            op: binding.creationOperationId,
            db: binding.dbUuid,
          )),
        });
      } finally {
        await db.close();
      }
      final store = await CommunityStore.open(
        scopeRoot: scopeRoot.path,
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
      expect(await store.meta('creation_receipt'), isNotNull);
      final decoded = await readRecord(path);
      expect(decoded['phase'], 'PUBLISHED');
      expect(decoded['creationOperationId'], binding.creationOperationId);
      expect(decoded['revision'], 3);
    });

    test('경계 임시 파일 잔재가 있어도 다음 open이 덮어쓰고 게시한다', () async {
      // 경계(PrivateFiles)는 .file-storage-part에 쓰고 rename한다.
      // 절단 잔재가 있어도 다음 open이 덮어쓰고 게시까지 이어간다.
      final path =
          '${dir.path}/cut-tmp-${DateTime.now().microsecondsSinceEpoch}.db';
      await Directory(path).parent.create(recursive: true);
      final binding = await CreationScope.ensureForOpen(
        path,
        scopeRoot: scopeRoot.path,
      );
      final db = await openDatabase(path, singleInstance: false);
      try {
        await db.execute(
          'CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)',
        );
        await db.insert('meta', {'key': 'local_dataset_id', 'value': 'x'});
        await db.insert('meta', {
          'key': 'creation_receipt',
          'value': jsonEncode(v2ReceiptFor(
            path,
            op: binding.creationOperationId,
            db: binding.dbUuid,
          )),
        });
      } finally {
        await db.close();
      }
      await CreationScope.advanceRecordToSqlPrepared(
        path,
        scopeRoot: scopeRoot.path,
      );
      final canonical = await CreationScopeRecord.canonicalize(path);
      final file = await CreationScopeRecord.fileFor(
        canonical,
        scopeRoot: scopeRoot.path,
      );
      await File('${file.path}.file-storage-part')
          .writeAsString('stale', flush: true);
      addTearDown(() async {
        try {
          await CommunityStore.closeForTest(path);
        } catch (_) {}
      });
      final store = await CommunityStore.open(
        scopeRoot: scopeRoot.path,
        path: path,
        factory: databaseFactoryFfi,
        creation: const CommunityCreation(
          creator: 'test-main',
          operation: 'pre-choice-bootstrap',
        ),
      );
      try {
        expect(await store.meta('creation_receipt'), isNotNull);
      } finally {
        await CommunityStore.closeForTest(path);
      }
      final decoded = CreationScopeRecord.decode(await file.readAsString());
      expect(decoded!['phase'], 'PUBLISHED');
      expect(File('${file.path}.file-storage-part').existsSync(), isFalse);
    });
  });

  group('일시 실패와 불일치 구분 (P3)', () {
    test('읽기 실패는 미룸 + 진단, 불일치는 조용 유지', () async {
      // 일시 실패: record family를 잠가 읽기를 막는다(전용 scope).
      final lockedScope =
          '${dir.path}/tscope-${DateTime.now().microsecondsSinceEpoch}';
      await Directory(lockedScope).create(recursive: true);
      final lockedPath = '$lockedScope-holder/sub/c.db';
      await Directory(lockedPath).parent.create(recursive: true);
      final binding = await CreationScope.ensureForOpen(
        lockedPath,
        scopeRoot: lockedScope,
      );
      final db = await openDatabase(lockedPath, singleInstance: false);
      try {
        await db.execute(
          'CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)',
        );
        await db.insert('meta', {'key': 'local_dataset_id', 'value': 'x'});
        await db.insert('meta', {
          'key': 'creation_receipt',
          'value': jsonEncode(v2ReceiptFor(
            lockedPath,
            op: binding.creationOperationId,
            db: binding.dbUuid,
          )),
        });
      } finally {
        await db.close();
      }
      await CreationScope.advanceRecordToSqlPrepared(
        lockedPath,
        scopeRoot: lockedScope,
      );
      await Process.run('chmod', ['000', lockedScope]);
      try {
        final deferred = await captureDeferredLines(() async {
          final store = await CommunityStore.open(
            scopeRoot: lockedScope,
            path: lockedPath,
            factory: databaseFactoryFfi,
          );
          try {
            expect(await store.meta('creation_receipt'), isNotNull);
          } finally {
            await CommunityStore.closeForTest(lockedPath);
          }
        });
        expect(deferred, isNotEmpty);
        // 읽지 못했으므로 게시하지 않는다.
        await Process.run('chmod', ['755', lockedScope]);
        final lockedFile = await CreationScopeRecord.fileFor(
          await CreationScopeRecord.canonicalize(lockedPath),
          scopeRoot: lockedScope,
        );
        final lockedDecoded =
            CreationScopeRecord.decode(await lockedFile.readAsString());
        expect(lockedDecoded!['phase'], 'SQL_PREPARED');
      } finally {
        await Process.run('chmod', ['755', lockedScope]);
      }
    });

    test('불일치는 진단 없이 조용 유지된다', () async {
      final path =
          '${dir.path}/mismatch-${DateTime.now().microsecondsSinceEpoch}.db';
      await Directory(path).parent.create(recursive: true);
      await CreationScope.ensureForOpen(path, scopeRoot: scopeRoot.path);
      final db = await openDatabase(path, singleInstance: false);
      try {
        await db.execute(
          'CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)',
        );
        await db.insert('meta', {'key': 'local_dataset_id', 'value': 'x'});
        await db.insert('meta', {
          'key': 'creation_receipt',
          'value': jsonEncode(v2ReceiptFor(path, op: 'other-op')),
        });
      } finally {
        await db.close();
      }
      await CreationScope.advanceRecordToSqlPrepared(
        path,
        scopeRoot: scopeRoot.path,
      );
      var emitted = 0;
      RuntimeDiagnostics.sink = (_) => emitted++;
      try {
        final store = await CommunityStore.open(
          scopeRoot: scopeRoot.path,
          path: path,
          factory: databaseFactoryFfi,
        );
        try {
          expect(await store.meta('creation_receipt'), isNotNull);
        } finally {
          await CommunityStore.closeForTest(path);
        }
      } finally {
        RuntimeDiagnostics.sink = null;
      }
      expect(emitted, 0);
      final decoded = await readRecord(path);
      expect(decoded['phase'], 'SQL_PREPARED');
    });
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

  test('새 파일의 genesis 뒤 record는 PUBLISHED까지 확정된다', () async {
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
    // SQL_PREPARED 단계는 advance 단위 시험이 고정한다. open 종단은 PUBLISHED다.
    // 단조 recordRevision: ensure 1 → advance 2 → publish 3 (계약 §3 ¶104).
    expect(decoded!['phase'], 'PUBLISHED');
    expect(decoded['creationOperationId'], binding.creationOperationId);
    expect(decoded['revision'], 3);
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
