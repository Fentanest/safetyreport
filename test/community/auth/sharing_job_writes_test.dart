import 'dart:async';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/sharing_job_writes.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late CommunityStore store;
  late SharingJobWrites writes;
  setUp(() async {
    sqfliteFfiInit();
    directory = await Directory.systemTemp.createTemp('sharing-job-writes-');
    store = await CommunityStore.open(scopeRoot: '${'${directory.path}/community.db'}.scope',
      path: '${directory.path}/community.db',
      factory: databaseFactoryFfi,
    );
    writes = SharingJobWrites(store);
  });
  tearDown(() async {
    await CommunityStore.closeForTest(store.path);
    await directory.delete(recursive: true);
  });

  test(
    'job control releases its SQL lease before the caller continues',
    () async {
      final value = await writes.job((tx) async {
        expect(SyncOperationAdmission.ownsCurrentSync, isTrue);
        expect(
          await tx.query(
            'leases',
            where: 'name=?',
            whereArgs: ['personal_sync'],
          ),
          hasLength(1),
        );
        await store.setMeta('job-test', 'committed', tx);
        return 7;
      });
      expect(value, 7);
      expect(await store.meta('job-test'), 'committed');
      expect(
        await store.db.query(
          'leases',
          where: 'name=?',
          whereArgs: ['personal_sync'],
        ),
        isEmpty,
      );
      expect(SyncOperationAdmission.ownsCurrentSync, isFalse);
    },
  );

  test(
    'collector without original owner never acquires a substitute',
    () async {
      var body = 0;
      await expectLater(
        writes.collector((tx) async {
          body++;
        }),
        throwsA(isA<AuthFenceWait>()),
      );
      expect(body, 0);
      expect(await store.db.query('leases'), isEmpty);
    },
  );

  test('checkpoint joins original owner without releasing its lease', () async {
    await SyncOperationAdmission.runPersonal(
      () async {
        final before = await store.db.query(
          'leases',
          where: 'name=?',
          whereArgs: ['personal_sync'],
        );
        await writes.collector((tx) async {
          expect(
            await tx.query(
              'leases',
              where: 'name=?',
              whereArgs: ['personal_sync'],
            ),
            before,
          );
          await store.setMeta('checkpoint-test', 'original', tx);
        });
        expect(
          await store.db.query(
            'leases',
            where: 'name=?',
            whereArgs: ['personal_sync'],
          ),
          before,
        );
      },
      null,
      openStore: () async => store,
    );
    expect(await store.meta('checkpoint-test'), 'original');
  });

  test('revision change inside checkpoint rolls back its write', () async {
    await SyncOperationAdmission.runPersonal(
      () async {
        await expectLater(
          writes.collector((tx) async {
            await store.setMeta('job-test', 'must-rollback', tx);
            await store.setMeta('work_generation', 'changed', tx);
          }),
          throwsStateError,
        );
      },
      null,
      openStore: () async => store,
    );
    expect(await store.meta('job-test'), isNull);
    expect(await store.meta('work_generation'), isNull);
  });

  test('busy independent job returns wait without entering SQL', () async {
    final entered = Completer<void>();
    final release = Completer<void>();
    final original = SyncOperationAdmission.runPersonal(
      () async {
        entered.complete();
        await release.future;
      },
      null,
      openStore: () async => store,
    );
    await entered.future;
    var body = 0;
    try {
      await expectLater(
        writes.job((tx) async {
          body++;
        }),
        throwsA(isA<AuthFenceWait>()),
      );
      expect(body, 0);
    } finally {
      release.complete();
      await original;
    }
  });
}
