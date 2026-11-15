// 모든 common open의 journal 확인 경계 시험 (optlink-4.1 Q2, OWNER).
//
// - 기록 없음·끝난 게시(PUBLISHED)는 그대로 연다.
// - 끊긴 게시(PLANNED·TARGET_DURABLE)는 같은 작업 기록으로 owner primitive에
//   이어하기를 맡긴다. 이 호스트에는 owner backend가 없으므로 거절로 닫히고
//   (fail-closed), 가짜 backend에서는 기록대로 이어하기가 불린다.
// - 파손된 기록은 "없음"으로 치지 않고 열지 않는다.
// - 거절이면 target을 만들지 않고 stage를 보존한다.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:app_file_storage/app_file_storage.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late Directory dir;

  setUpAll(() async {
    dir = await Directory.systemTemp.createTemp('sr_pub_open_');
    await databaseFactoryFfi.setDatabasesPath(dir.path);
  });

  tearDownAll(() async {
    await dir.delete(recursive: true);
  });

  tearDown(() async {
    DatabaseStorage.debugNativeBridge = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(DatabaseStorage.channel, null);
  });

  String journalJson({
    required String stage,
    required String target,
    String phase = 'PLANNED',
  }) => jsonEncode({
    'format': 1,
    'op': 'op-1',
    'stage': stage,
    'target': target,
    'dev': 11,
    'ino': 22,
    'hash': 'c' * 64,
    'epoch': 3,
    'strategy': 'link_then_unlink',
    'phase': phase,
  });

  Future<String> freshPath(String name) async {
    final path = '${dir.path}/$name-${DateTime.now().microsecondsSinceEpoch}.db';
    addTearDown(() async {
      try {
        await CommunityStore.closeForTest(path);
      } catch (_) {}
    });
    return path;
  }

  test('기록 없음·끝난 게시는 그대로 연다', () async {
    final path = await freshPath('plain');
    final store = await CommunityStore.open(scopeRoot: '$path.scope', 
      path: path,
      factory: databaseFactoryFfi,
    );
    expect(await store.meta('schema_version'), '$communityStoreSchemaVersion');
    await CommunityStore.closeForTest(path);

    final path2 = await freshPath('published');
    final stage = File('$path2.publish-stage')..writeAsStringSync('x');
    addTearDown(() async {
      if (await stage.exists()) await stage.delete();
    });
    await File('$path2.publish-journal').writeAsString(
      journalJson(stage: stage.path, target: path2, phase: 'PUBLISHED'),
    );
    addTearDown(() async {
      final j = File('$path2.publish-journal');
      if (await j.exists()) await j.delete();
    });
    final store2 = await CommunityStore.open(scopeRoot: '$path2.scope', 
      path: path2,
      factory: databaseFactoryFfi,
    );
    expect(await store2.meta('schema_version'), '$communityStoreSchemaVersion');
  });

  test('끊긴 게시는 backend 없이 fail-closed로 닫힌다', () async {
    final path = await freshPath('interrupted');
    final stage = File('$path.publish-stage')..writeAsStringSync('staged-bytes');
    addTearDown(() async {
      if (await stage.exists()) await stage.delete();
    });
    await File('$path.publish-journal').writeAsString(
      journalJson(stage: stage.path, target: path),
    );
    addTearDown(() async {
      final j = File('$path.publish-journal');
      if (await j.exists()) await j.delete();
    });
    // 이 호스트에는 owner backend가 없다: 채널을 건드리지 않고 거절한다.
    await expectLater(
      CommunityStore.open(scopeRoot: '$path.scope', path: path, factory: databaseFactoryFfi),
      throwsA(isA<UnsupportedError>()),
    );
    expect(File(path).existsSync(), isFalse, reason: 'target을 만들지 않는다');
    expect(await stage.exists(), isTrue, reason: 'stage를 보존한다');
  });

  test('파손된 기록은 없음으로 치지 않고 열지 않는다', () async {
    final path = await freshPath('corrupt');
    await File('$path.publish-journal').writeAsString('{broken');
    addTearDown(() async {
      final j = File('$path.publish-journal');
      if (await j.exists()) await j.delete();
    });
    await expectLater(
      CommunityStore.open(scopeRoot: '$path.scope', path: path, factory: databaseFactoryFfi),
      throwsA(isA<PublicationJournalCorrupt>()),
    );
    expect(File(path).existsSync(), isFalse);
  });

  test('가짜 backend에서는 기록대로 이어하기가 불린다', () async {
    DatabaseStorage.debugNativeBridge = true;
    final seen = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(DatabaseStorage.channel, (call) async {
          seen.add(call);
          if (call.method == 'dbPublishNoReplace') return 'published';
          if (call.method == 'dbEnsureDatabaseParent') {
            // Native creates the app's databases directory (9cb3d2ee DB-parent entry).
            Directory((call.arguments as Map)['path'] as String).createSync(recursive: true);
            return true;
          }
          if (call.method == 'dbResolve') {
            final p = (call.arguments as Map)['path'] as String;
            return {'path': p, 'family': ''};
          }
          throw StateError('unexpected ${call.method}');
        });
    final path = await freshPath('resume');
    final stage = File('$path.publish-stage')..writeAsStringSync('staged-bytes');
    addTearDown(() async {
      if (await stage.exists()) await stage.delete();
    });
    await File('$path.publish-journal').writeAsString(
      journalJson(stage: stage.path, target: path),
    );
    addTearDown(() async {
      final j = File('$path.publish-journal');
      if (await j.exists()) await j.delete();
    });
    final store = await CommunityStore.open(scopeRoot: '$path.scope', 
      path: path,
      factory: databaseFactoryFfi,
    );
    expect(await store.meta('schema_version'), '$communityStoreSchemaVersion');
    final published = seen.where((c) => c.method == 'dbPublishNoReplace');
    expect(published, hasLength(1));
    final args = published.single.arguments as Map;
    expect(args['op'], 'op-1');
    expect(args['stage'], stage.path);
    expect(args['target'], path);
  });

  test('이어하기 거절이면 열고 있던 target 없이 닫힌다', () async {    DatabaseStorage.debugNativeBridge = true;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(DatabaseStorage.channel, (call) async {
          // Answer as the native owner does: the F6 fence (resolve + open
          // allowed, checked before any write since the OWNER integration)
          // passes, and only the resumed publication is refused.
          switch (call.method) {
            case 'dbResolve':
              final path = (call.arguments as Map)['path'] as String;
              return {'path': path, 'family': ''};
            case 'transferCommunityOpenAllowed':
              return true;
            case 'dbEnsureDatabaseParent':
              // Native creates the app's databases directory (9cb3d2ee DB-parent entry).
              Directory((call.arguments as Map)['path'] as String).createSync(recursive: true);
              return true;
            case 'dbPublishNoReplace':
              throw PlatformException(
                code: 'PUBLISH_REFUSED',
                details: 'conflict',
              );
            default:
              throw PlatformException(code: 'UNEXPECTED_${call.method}');
          }
        });
    final path = await freshPath('refused');
    final stage = File('$path.publish-stage')..writeAsStringSync('staged-bytes');
    addTearDown(() async {
      if (await stage.exists()) await stage.delete();
    });
    await File('$path.publish-journal').writeAsString(
      journalJson(stage: stage.path, target: path),
    );
    addTearDown(() async {
      final j = File('$path.publish-journal');
      if (await j.exists()) await j.delete();
    });
    await expectLater(
      CommunityStore.open(scopeRoot: '$path.scope', path: path, factory: databaseFactoryFfi),
      throwsA(
        isA<PublishRefused>().having((e) => e.code, 'code', 'conflict'),
      ),
    );
    expect(File(path).existsSync(), isFalse);
    expect(await stage.exists(), isTrue);
  });

  test('고정 namespace 밖 journal·stage로는 이어하지 않는다', () async {
    final path = await freshPath('scoped');
    // journal이 다른 target·stage를 가리키면 이 파일의 것이 아니다.
    await File('$path.publish-journal').writeAsString(
      jsonEncode({
        'format': 1,
        'op': 'op-1',
        'stage': '/elsewhere/stage.db',
        'target': '/elsewhere/target.db',
        'dev': 11,
        'ino': 22,
        'hash': 'c' * 64,
        'epoch': 3,
        'strategy': 'link_then_unlink',
        'phase': 'PLANNED',
      }),
    );
    addTearDown(() async {
      final j = File('$path.publish-journal');
      if (await j.exists()) await j.delete();
    });
    await expectLater(
      CommunityStore.open(scopeRoot: '$path.scope', path: path, factory: databaseFactoryFfi),
      throwsA(isA<StateError>()),
    );
    expect(File(path).existsSync(), isFalse);
  });
}
