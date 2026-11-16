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

  test('루트는 플랫폼 확정 값만 쓴다 (추정·폴백 0)', () async {
    // 추정 규칙 없음: Android 채널 확정값만 쓰고, 그 밖은 typed 거절이다.
    // 시험은 scopeRoot 명시 인자로 주입한다(전역 가변 정적 없음).
    final dir = await Directory.systemTemp.createTemp('sr_roots_');
    try {
      final scope = '${dir.path}/scope';
      // 채널 정상: family 경로를 돌려주되 디렉터리를 만들지 않는다(읽기 안전).
      final family = await CreationScopeRoots.resolveWith(
        fetch: () async => dir.path,
        isAndroid: true,
        isIOS: false,
      );
      expect(family, endsWith('creation-scope'));
      expect(Directory(family).existsSync(), isFalse);
      // fileFor 명시 주입: 플랫폼·채널을 보지 않는다.
      final f = await CreationScopeRecord.fileFor(
        '/any/target.db',
        scopeRoot: scope,
      );
      expect(f.path, startsWith(scope));
      expect(f.path, endsWith('.creation-record.json'));
    } finally {
      await dir.delete(recursive: true);
    }
  });

  test('채널 값이 없거나 깨지면 typed 실패한다 (조용한 추정 0)', () async {
    Future<void> fails(Future<String?> Function() fetch) async {
      await expectLater(
        CreationScopeRoots.resolveWith(
          fetch: fetch,
          isAndroid: true,
          isIOS: false,
        ),
        throwsA(isA<CreationScopeException>()),
      );
    }

    await fails(() async => null);
    await fails(() async => '');
    await fails(() async => throw MissingPluginException());
  });

  test('iOS는 typed 거절이다 (폴백 0, M10)', () async {
    // M10(iOS 분기를 폴백으로 바꿈)이 죽는다: 호스트에서 Platform.isIOS를
    // 만들 수 없으므로 플랫폼 판정은 주입 값으로 시험한다.
    await expectLater(
      CreationScopeRoots.resolveWith(
        fetch: () async => '/native/no-backup',
        isAndroid: false,
        isIOS: true,
      ),
      throwsA(
        isA<CreationScopeException>().having(
          (e) => e.code,
          'code',
          CreationScopeFailure.rootUnavailable,
        ),
      ),
    );
  });

  test('데스크탑 호스트는 typed 거절이다 (폴백 0)', () async {
    // 제품 resolve()에 테스트 전용 폴백이 없다: Android가 아니면 거절이다.
    await expectLater(
      CreationScopeRoots.resolveWith(
        fetch: () async => '/native/no-backup',
        isAndroid: false,
        isIOS: false,
      ),
      throwsA(
        isA<CreationScopeException>().having(
          (e) => e.code,
          'code',
          CreationScopeFailure.rootUnavailable,
        ),
      ),
    );
    // 제품 resolve()도 데스크탑 호스트(단위 시험 실행 환경)에서 typed 실패다.
    await expectLater(
      CreationScopeRoots.resolve(),
      throwsA(isA<CreationScopeException>()),
    );
    CreationScopeRoots.debugReset();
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

  // Dart·Kotlin 공유 vector(test/fixtures/creation_scope_record_format1_vectors.json).
  // Kotlin CreationScopeRecordTest.sharedFormat1Vectors가 같은 파일을 읽어 같은
  // 바이트를 단언한다 — 13키 record 모양이 두 언어에서 한 값으로 묶인다.
  Map<String, Object?> sharedVectors() =>
      jsonDecode(
            File(
              'test/fixtures/creation_scope_record_format1_vectors.json',
            ).readAsStringSync(),
          )
          as Map<String, Object?>;

  test('공유 vector: 13키 encode 바이트·decode 값이 고정이다', () {
    final records = sharedVectors()['records'] as List;
    expect(records, isNotEmpty);
    for (final r in records.cast<Map<String, Object?>>()) {
      final f = (r['fields'] as Map).cast<String, Object?>();
      final encoded = CreationScopeRecord.encode(
        creationOperationId: f['creationOperationId'] as String,
        logicalStore: f['logicalStore'] as String,
        stage: f['stage'] as String,
        dbUuid: f['dbUuid'] as String,
        creator: f['creator'] as String,
        operation: f['operation'] as String,
        installationId: f['installationId'] as String?,
        origin: f['origin'] as String,
        revision: f['revision'] as int,
        phase: f['phase'] as String,
        activation: f['activation'] as String?,
        intakeDigest: f['intakeDigest'] as String?,
      );
      expect(encoded, r['encoded'], reason: '${r['name']}');
      expect(
        (jsonDecode(encoded) as Map).keys.toList(),
        [
          'format',
          'creationOperationId',
          'logicalStore',
          'stage',
          'dbUuid',
          'creator',
          'operation',
          'installationId',
          'origin',
          'revision',
          'phase',
          'activation',
          'intakeDigest',
        ],
        reason: '${r['name']}: 13키 고정 순서',
      );
      expect(
        CreationScopeRecord.decode(r['encoded'] as String),
        f,
        reason: '${r['name']}',
      );
    }
  });

  test('공유 vector: 12키(intakeDigest 없음)·빈 digest·추가 키는 거절', () {
    final rejected = sharedVectors()['rejected'] as List;
    final names = [
      for (final r in rejected.cast<Map<String, Object?>>()) r['name'],
    ];
    expect(names, contains('twelve_key_without_intakeDigest'));
    for (final r in rejected.cast<Map<String, Object?>>()) {
      expect(
        CreationScopeRecord.decode(r['raw'] as String),
        isNull,
        reason: '${r['name']}',
      );
    }
  });

  test('12키 genesis 모양은 Dart에서도 파손이다 (13키 필수)', () {
    final genesis = CreationScopeRecord.encode(
      creationOperationId: '00000000-0000-4000-8000-000000000001',
      logicalStore: '/d/community.db',
      stage: '/d/community.db.publish-stage',
      dbUuid: 'db-1',
      creator: 'test-main',
      operation: 'pre-choice-bootstrap',
    );
    expect(genesis, endsWith(',"intakeDigest":null}'));
    expect(CreationScopeRecord.decode(genesis)!['intakeDigest'], isNull);
    final twelve = genesis.replaceFirst(',"intakeDigest":null', '');
    expect((jsonDecode(twelve) as Map).length, 12);
    expect(CreationScopeRecord.decode(twelve), isNull);
  });
}
