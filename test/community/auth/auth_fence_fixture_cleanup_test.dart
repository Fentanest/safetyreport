// FenceFixture 정리 순서와 실패 경로.
//
// 시험 파일의 tearDown(호스트 종료·게이트 갱신 등)은 fixture DB가 열린 채로 돌고,
// 그다음 fixture 검증·DB 닫기·폴더 삭제가 돈다. 앞 정리나 열기가 실패해도
// 폴더는 남지 않고, 오류는 원래 객체 그대로 나온다.

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';

import '../temp_store_cleanup.dart';
import 'auth_fence_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('test-owned fixture', () {
    late FenceFixture fixture;
    tearDown(() {
      expect(fixture.store.db.isOpen, isTrue);
    });
    tearDownAll(() async {
      try {
        expect(fixture.store.db.isOpen, isFalse);
        expect(fixture.dir.existsSync(), isFalse);
      } finally {
        await _forceRemove(fixture);
      }
    });
    test(
      'the outer teardown closes a body-local fixture after file teardown',
      () async {
        fixture = FenceFixture();
        await fixture.open();
      },
    );
  });

  group('파일 tearDown 순서', () {
    late FenceFixture f;
    setUp(() async {
      f = FenceFixture();
      await f.open();
    });
    tearDown(
      () => closeFenceAfter(() => f, () async {
        // 이 자리(호스트 종료 등)에서는 fixture DB가 아직 열려 있어야 한다.
        expect(
          f.store.db.isOpen,
          isTrue,
          reason: 'fixture DB가 파일 tearDown보다 먼저 닫혔다',
        );
        expect(f.dir.existsSync(), isTrue);
        expect(await f.keys, ['in-test']);
      }),
    );

    test('파일 tearDown이 도는 동안 fixture DB는 열려 있다', () async {
      await f.store.db.insert('probe', {'k': 'in-test', 'v': '1'});
    });
  });

  test('앞 정리가 던져도 fixture를 닫고 폴더를 지우며, 앞 정리 오류를 그대로 낸다', () async {
    final f = FenceFixture();
    await f.open();
    addTearDown(() => _forceRemove(f));
    final hostStop = StateError('injected host stop failure');
    var dbOpenDuringBefore = false;
    Object? thrown;
    try {
      await closeFenceAfter(() => f, () {
        dbOpenDuringBefore = f.store.db.isOpen;
        throw hostStop;
      });
    } catch (e) {
      thrown = e;
    }
    expect(dbOpenDuringBefore, isTrue);
    expect(f.store.db.isOpen, isFalse);
    expect(f.dir.existsSync(), isFalse);
    expect(thrown, same(hostStop));
  });

  test('열기가 DB를 연 뒤 실패하면 그 자리에서 닫고 폴더를 지운 뒤 원래 오류를 낸다', () async {
    final injected = const FormatException('injected seed failure');
    final factory = FaultyFactory(
      insertError: injected,
      insertTable: 'auth_authority',
    );
    final f = FenceFixture()..factory = factory;
    addTearDown(() => _forceRemove(f));
    await expectLater(f.open(), throwsA(same(injected)));
    expect(factory.opened, hasLength(1));
    expect(factory.opened.single.isOpen, isFalse);
    expect(f.dir.existsSync(), isFalse);
    // 정리는 끝났으므로 뒤에 부르는 close()는 아무것도 하지 않는다.
    await f.close();
  });

  test('열기 실패와 닫기 실패가 함께 나면 폴더를 남기고 두 오류를 모두 낸다', () async {
    final seedError = const FormatException('injected seed failure');
    final closeError = StateError('injected close failure');
    final factory = FaultyFactory(
      insertError: seedError,
      insertTable: 'auth_authority',
      firstCloseError: closeError,
    );
    final f = FenceFixture()..factory = factory;
    addTearDown(() => _forceRemove(f, factory.opened));
    Object? thrown;
    try {
      await f.open();
    } catch (e) {
      thrown = e;
    }
    final db = factory.opened.single;
    expect(db.isOpen, isTrue);
    expect(f.dir.existsSync(), isTrue, reason: '열린 DB의 폴더를 지웠다');
    await CommunityStore.closeForTest(db.path);
    expect(db.isOpen, isTrue, reason: '닫지 못한 store가 캐시에 남았다');
    expect(thrown, isA<TempCleanupError>());
    final error = thrown! as TempCleanupError;
    expect(error.cause?.error, same(seedError));
    expect(error.failures.single.error, same(closeError));
    expect(error.kept, isTrue);
    expect(error.target, f.dir.path);
  });
}

/// 시험이 실패해 남은 것이 있으면 치운다.
Future<void> _forceRemove(
  FenceFixture f, [
  List<FaultyDatabase> opened = const [],
]) async {
  for (final db in opened) {
    if (db.real.isOpen) await db.real.close();
  }
  final dir = f.dir;
  if (await dir.exists()) {
    await CommunityStore.closeForTest('${dir.path}/community.db');
    await dir.delete(recursive: true);
  }
}
