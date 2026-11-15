// optlink-4.9 gate 1 고정 resolver·format1 코덱 시험 (Dart 쪽).
//
// 키 벡터는 하드코딩(구현 미러링이 아니라 고정 결정을 값으로 둔다).
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/creation_scope_record.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  test('keyFor는 고정 벡터와 같다', () {
    expect(
      CreationScopeRecord.keyFor(
        '/data/data/com.fentanest.mysafetyreport/databases/community.db',
      ),
      '8a349f42f2452fc968777b42c881a5009c50b531ee23e3f199286cf4d7a4feec',
    );
    expect(
      CreationScopeRecord.keyFor('/tmp/x.db'),
      '900166bae0ec1ca9c1b90d829014792e82e9a8cd5026b2acffc8b53cbbb8e6e6',
    );
  });

  test('family 이름은 고정이다', () {
    const key = '8a34';
    expect(
      CreationScopeRecord.fileName(key),
      '8a34.creation-record.json',
    );
    expect(
      CreationScopeRecord.tmpName(key),
      '8a34.creation-record.json.tmp',
    );
    expect(
      CreationScopeRecord.bakName(key),
      '8a34.creation-record.json.bak',
    );
  });

  test('루트는 플랫폼 확정 값을 쓰고 시험에서는 주입한다', () async {
    // 추정 규칙 없음: resolve()는 네이티브 확정값(또는 테스트 주입)만 쓴다.
    CreationScopeRoots.debugRootOverride = '/tmp/creation-scope-test-root';
    try {
      expect(await CreationScopeRoots.resolve(), '/tmp/creation-scope-test-root');
      final f = await CreationScopeRecord.fileFor('/any/target.db');
      expect(f.path, startsWith('/tmp/creation-scope-test-root/'));
      expect(f.path, endsWith('.creation-record.json'));
    } finally {
      CreationScopeRoots.debugRootOverride = null;
      CreationScopeRoots.debugReset();
    }
    // 주입이 없을 때 데스크탑 호스트는 isolate별 테스트 전용 폴백을 쓴다
    // (공유 /tmp/no_backup이 아니다).
    final fallback = await CreationScopeRoots.resolve();
    expect(fallback, contains('creation-scope'));
    expect(fallback.contains('/tmp/no_backup/'), isFalse);
    CreationScopeRoots.debugReset();
  });

  test('채널 값이 없거나 깨지면 typed 실패한다 (조용한 추정 0)', () async {
    await expectLater(
      CreationScopeRoots.resolveWith(() async => null),
      throwsA(isA<CreationScopeException>()),
    );
    await expectLater(
      CreationScopeRoots.resolveWith(() async => ''),
      throwsA(isA<CreationScopeException>()),
    );
    await expectLater(
      CreationScopeRoots.resolveWith(
        () async => throw MissingPluginException(),
      ),
      throwsA(isA<CreationScopeException>()),
    );
    final dir =
        await Directory('${await getDatabasesPath()}/resolveWith-ok')
            .create(recursive: true);
    try {
      final family = await CreationScopeRoots.resolveWith(
        () async => dir.path,
      );
      expect(family, endsWith('creation-scope'));
      expect(Directory(family).existsSync(), isTrue);
    } finally {
      await dir.delete(recursive: true);
    }
  });

  test('format1 라운드트립 + 엄격 거절', () {
    final raw = CreationScopeRecord.encode(
      creationOperationId: '00000000-0000-4000-8000-000000000001',
      logicalStore: '/d/community.db',
      stage: '/d/community.db.publish-stage',
      dbUuid: 'db-1',
      creator: 'test-main',
      operation: 'pre-choice-bootstrap',
    );
    final decoded = CreationScopeRecord.decode(raw);
    expect(decoded, isNotNull);
    expect(
      decoded!['creationOperationId'],
      '00000000-0000-4000-8000-000000000001',
    );
    expect(decoded['logicalStore'], '/d/community.db');
    expect(decoded['stage'], '/d/community.db.publish-stage');
    expect(decoded['installationId'], isNull);
    expect(decoded['origin'], 'original_creation');
    expect(decoded['revision'], 1);
    expect(decoded['phase'], 'PREPARED');
    // 고정 모양 위반은 전부 null.
    expect(CreationScopeRecord.decode(null), isNull);
    expect(CreationScopeRecord.decode(''), isNull);
    expect(CreationScopeRecord.decode('not-json'), isNull);
    expect(CreationScopeRecord.decode('{"format":2}'), isNull);
    expect(
      CreationScopeRecord.decode(
        jsonEncode({'format': 1, 'creationOperationId': 'x'}),
      ),
      isNull,
      reason: '필드 부족은 파손이다',
    );
    expect(
      CreationScopeRecord.decode(raw.replaceAll('"revision":1', '"revision":"1"')),
      isNull,
      reason: '형식 위반은 파손이다',
    );
    // unknown 키가 있으면 거절한다(버전은 format으로만 올린다).
    final withExtra = (jsonDecode(raw) as Map<String, dynamic>)
      ..['unknownFuture'] = 1;
    expect(
      CreationScopeRecord.decode(jsonEncode(withExtra)),
      isNull,
      reason: 'extra 키는 거절이다',
    );
  });
}
