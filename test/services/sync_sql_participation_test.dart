// 수집 중 전송의 admission 접점: 원 owner의 SQL-only 참가권 + seal/join.
// 실제 저장소로 돈다(일반 async 시험).
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory dir;
  late CommunityStore store;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('sql-participation-');
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope',
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
  });

  tearDown(() async {
    try {
      await CommunityStore.closeForTest('${dir.path}/community.db');
    } catch (_) {}
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  Future<T> collect<T>(Future<T> Function() body) =>
      SyncOperationAdmission.run(
        body,
        'busy' as T,
        openStore: () async => store,
      );

  test('no participation outside a collection', () {
    expect(SyncOperationAdmission.issueSqlParticipation(), isNull);
  });

  test('collection issues a live participation for short SQL', () async {
    final result = await collect(() async {
      final participation = SyncOperationAdmission.issueSqlParticipation();
      expect(participation, isNotNull);
      expect(participation!.isLive, isTrue);
      final out = await participation.runSql(() async {
        await store.db.insert('meta', {'key': 'p1', 'value': 'v'});
        return 'sql-ok';
      });
      expect(out, 'sql-ok');
      return 'done';
    });
    expect(result, 'done');
    expect(await store.meta('p1'), 'v');
  });

  test('account change guard cannot issue a participation', () async {
    final result = await SyncOperationAdmission.runAccountChange(
      (guard) async {
        expect(SyncOperationAdmission.issueSqlParticipation(), isNull);
        return 'ok';
      },
      'busy',
      refreshScope: () async {},
      checkMemory: () {},
      openStore: () async => store,
    );
    expect(result, 'ok');
  });

  test('scope change rejects participation without killing the collector',
      () async {
    final result = await collect(() async {
      final participation = SyncOperationAdmission.issueSqlParticipation();
      expect(participation, isNotNull);
      await store.setMeta('access_denial_revision_v1', '7');
      await store.setMeta('access_explicit_denial_v1', 'consent_required');
      await expectLater(
        participation!.runSql(() async => 'unreached'),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            'sync_participation_scope_changed',
          ),
        ),
      );
      // 수집자는 살아 있다. 공유 거절이 개인 수집을 취소하지 않는다.
      await store.setMeta('access_denial_revision_v1', '0');
      await store.db.delete(
        'meta',
        where: 'key=?',
        whereArgs: ['access_explicit_denial_v1'],
      );
      final out = await participation.runSql(() async {
        await store.db.insert('meta', {'key': 'p2', 'value': 'v'});
        return 'sql-ok-again';
      });
      expect(out, 'sql-ok-again');
      await SyncOperationAdmission.checkOwnership();
      return 'continued';
    });
    expect(result, 'continued');
  });

  test('requireInTx validates inside the caller transaction', () async {
    await collect(() async {
      final participation = SyncOperationAdmission.issueSqlParticipation()!;
      await store.transaction((tx) async {
        await participation.requireInTx(tx);
        await tx.insert('meta', {'key': 'p4', 'value': 'v'});
      });
      expect(await store.meta('p4'), 'v');
      await store.setMeta('access_denial_revision_v1', '9');
      await store.transaction((tx) async {
        await expectLater(
          participation.requireInTx(tx),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              'sync_participation_scope_changed',
            ),
          ),
        );
      });
      await store.setMeta('access_denial_revision_v1', '0');
      return 'done';
    });
  });

  test('requireInTx rejects a foreign transaction with cloned values', () async {
    final foreignDir = await Directory.systemTemp.createTemp('foreign-tx-');
    final foreign = await CommunityStore.open(scopeRoot: '${'${foreignDir.path}/community.db'}.scope',
      path: '${foreignDir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    try {
      // 원 DB와 같은 값들을 복제해 넣는다. 값만 같아서는 통과하지 못한다.
      await collect(() async {
        final participation = SyncOperationAdmission.issueSqlParticipation()!;
        final originalLease = await store.db.query(
          'leases',
          where: 'name=?',
          whereArgs: ['personal_sync'],
        );
        await foreign.db.delete('leases');
        for (final row in originalLease) {
          await foreign.db.insert('leases', Map<String, Object?>.from(row));
        }
        for (final key in const [
          'work_generation',
          'access_denial_revision_v1',
        ]) {
          final value = await store.meta(key);
          if (value != null) await foreign.setMeta(key, value);
        }
        await expectLater(
          foreign.transaction(
            (tx) => participation.requireInTx(tx),
          ),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              'sync_participation_scope_changed',
            ),
          ),
        );
        // 원 DB의 tx는 통과한다.
        await store.transaction((tx) async {
          await participation.requireInTx(tx);
        });
        return 'done';
      });
    } finally {
      try {
        await CommunityStore.closeForTest('${foreignDir.path}/community.db');
      } catch (_) {}
      try {
        await foreignDir.delete(recursive: true);
      } catch (_) {}
    }
  });

  test('ended collection rejects new participation', () async {
    SyncSqlParticipation? held;
    await collect(() async {
      held = SyncOperationAdmission.issueSqlParticipation();
      return 'done';
    });
    expect(held, isNotNull);
    expect(held!.isLive, isFalse);
    await expectLater(
      held!.runSql(() async => 'unreached'),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          'sync_participation_ended',
        ),
      ),
    );
  });

  test('detached HTTP has no re-entry but the owner stays', () async {
    final result = await collect(() async {
      return SyncOperationAdmission.runDetached(() async {
        expect(SyncOperationAdmission.ownsCurrentSync, isFalse);
        expect(SyncOperationAdmission.hasOwner, isTrue);
        // 같은 lease를 다시 잡으려 하지 않고 바쁨으로 끝낸다.
        final nested = await SyncOperationAdmission.run(
          () async => 'joined',
          'busy',
          openStore: () async => store,
        );
        expect(nested, 'busy');
        return 'detached-ok';
      });
    });
    expect(result, 'detached-ok');
  });

  test('sealed collection joins registered SQL before releasing', () async {
    var sqlDone = false;
    final release = Completer<void>();
    // 300ms 뒤 SQL을 풀어준다. 수집 본문은 등록까지만 보장하고 끝낸다.
    unawaited(
      Future<void>.delayed(const Duration(milliseconds: 300)).then(
        (_) => release.complete(),
      ),
    );
    final result = await collect(() async {
      final participation = SyncOperationAdmission.issueSqlParticipation()!;
      final started = Completer<void>();
      unawaited(
        participation.runSql(() async {
          started.complete();
          await release.future;
          await store.db.insert('meta', {'key': 'p3', 'value': 'v'});
          sqlDone = true;
          return 'late-sql';
        }).then<void>((_) {}),
      );
      // SQL이 실제 등록된 뒤에야 본문을 끝낸다.
      await started.future;
      return 'collector-done-first';
    });
    expect(result, 'collector-done-first');
    expect(sqlDone, isTrue, reason: '종료 때 등록된 SQL을 join한다');
    expect(await store.meta('p3'), 'v');
  });

  test('failed SQL: caller gets the error, no unhandled leak, seal joins', () async {
    final errors = <Object>[];
    late SyncSqlParticipation held;
    await runZonedGuarded(() async {
      final result = await collect(() async {
        held = SyncOperationAdmission.issueSqlParticipation()!;
        // (1) caller가 같은 오류를 받는다.
        await expectLater(
          held.runSql(() async => throw StateError('upload-sql-boom')),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              'upload-sql-boom',
            ),
          ),
        );
        return 'continued';
      });
      expect(result, 'continued');
    }, (Object e, StackTrace _) => errors.add(e));
    // (2) unhandled error가 zone에 나오지 않는다.
    expect(errors, isEmpty);
    // (3) seal의 join이 끝났다(위 collect가 반환됐다).
    // (4) 끝난 뒤 새 참가는 거절된다.
    await expectLater(
      held.runSql(() async => 'unreached'),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          'sync_participation_ended',
        ),
      ),
    );
    expect(errors, isEmpty);
  });

  test('synchronous callback throw settles the slot and propagates', () async {
    final errors = <Object>[];
    await runZonedGuarded(() async {
      final result = await collect(() async {
        final participation =
            SyncOperationAdmission.issueSqlParticipation()!;
        // 동기 throw도 caller가 같은 오류로 받고 zone에 새지 않는다.
        await expectLater(
          participation.runSql(() => throw StateError('sync-boom')),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              'sync-boom',
            ),
          ),
        );
        return 'continued';
      });
      expect(result, 'continued');
    }, (Object e, StackTrace _) => errors.add(e));
    expect(errors, isEmpty);
  });

  test('personal collection can also issue participation', () async {
    final result = await SyncOperationAdmission.runPersonal(
      () async {
        final participation = SyncOperationAdmission.issueSqlParticipation();
        expect(participation, isNotNull);
        return 'ok';
      },
      'busy',
      openStore: () async => store,
    );
    expect(result, 'ok');
  });
}
