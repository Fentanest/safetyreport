// creation receipt 계약 시험 (optlink-4 R1, OWNER).
//
// - 새 파일은 처음 만들 때 같은 단계 트랜잭션에서 receipt를 남긴다.
// - 이미 있던 파일에는 사후 부착하지 않는다(legacy는 receipt 없음).
// - 두 번째 open·다른 creation 지정·동시 첫열기 경합도 먼저 기록을 덮지 않는다.
// - 파손된 receipt는 parse 실패(null)이지 "없음"으로 둔갑하지 않는다.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();
  late Directory dir;

  setUpAll(() async {
    dir = await Directory.systemTemp.createTemp('sr_creation_');
    await databaseFactoryFfi.setDatabasesPath(dir.path);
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
    final store = await CommunityStore.open(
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
    expect(decoded['v'], 1);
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
    final first = await CommunityStore.open(
      path: path,
      factory: databaseFactoryFfi,
      creation: const CommunityCreation(
        creator: 'first',
        operation: 'first-op',
      ),
    );
    final firstRaw = await first.meta('creation_receipt');
    await CommunityStore.closeForTest(path);
    final second = await CommunityStore.open(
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
    final store = await CommunityStore.open(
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
      };

  test('v2 receipt는 새 필드와 함께 읽힌다', () {
    // fail-first: v2는 현행 모양이어야 한다. 오늘은 null로 버려진다.
    final receipt = CommunityCreationReceipt.parse(jsonEncode(v2Json()));
    expect(receipt, isNotNull, reason: 'v2는 현행 모양이다');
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

  test('새 파일의 genesis는 receipt v2를 같은 트랜잭션의 D와 함께 남긴다', () async {
    final store = await openFresh(
      creation: const CommunityCreation(
        creator: 'test-main',
        operation: 'pre-choice-bootstrap',
      ),
    );
    final raw = await store.meta('creation_receipt');
    expect(raw, isNotNull);
    final decoded = jsonDecode(raw!) as Map;
    expect(decoded['v'], 2, reason: '새 기록은 v2 모양이다');
    expect(decoded['creationOperationId'], isNotEmpty);
    expect(
      decoded['dbUuid'],
      await store.meta('local_dataset_id'),
      reason: 'UUID D와 receipt는 같은 genesis 트랜잭션에서 커밋한다',
    );
  });
}
