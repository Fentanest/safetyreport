import 'dart:async';
import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/authorized_sql.dart' as auth;
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/product_authority.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';

import '../auth/auth_fence_fixture.dart';

class _Units implements AuthBusinessUnitProvider {
  _Units(this.fixture);
  final FenceFixture fixture;
  int entered = 0, ended = 0;
  @override
  Future<T> withUnit<T>(
    String dbUuid,
    Future<T> Function(AuthExecutionContext) body,
  ) async {
    expect(SyncOperationAdmission.hasOwner, isFalse);
    entered++;
    try {
      return await AuthExecutionContext.run(fixture.native, body);
    } finally {
      ended++;
    }
  }
}

class _Reader implements auth.AuthSessionReader {
  @override
  Future<auth.AuthSessionIdentity?> readIdentity() async =>
      const auth.AuthSessionIdentity(owner: 'A', loginInstance: 'A-1');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FenceFixture f;
  late _Units units;
  var sharing = true;
  setUp(() async {
    f = FenceFixture();
    await f.open();
    await f.store.setMeta('local_dataset_id', 'local');
    await f.store.setContext({
      'dataset_key': 'd' * 64,
      'contributor_fingerprint': sha256
          .convert(utf8.encode('sr-community-account|v1|A'))
          .toString()
          .substring(0, 32),
      'connection_id': 'connection',
      'consent_grant_id': 'grant',
      'writer_epoch': 1,
      'policy_version': 'policy',
      'source_app': 'safetyreport-mobile',
      'source_mode': 'standalone',
    });
    units = _Units(f);
    AuthCommitFenceBindings.businessUnits = units;
    SyncOperationAdmission.ownershipSessionsForTest = _Reader();
    sharing = true;
  });
  tearDown(() async {
    AuthCommitFenceBindings.businessUnits = null;
    SyncOperationAdmission.ownershipSessionsForTest = null;
    await f.close();
  });

  Future<T> run<T>(Future<T> Function(NormalProductAuthority) body) =>
      NormalProductAuthority.run(
        store: f.store,
        owner: 'A',
        readSession: f.readSession,
        isSharingActive: () async => sharing,
        body: body,
      );

  test(
    'HTTP gap has no sync lease or SQL permit, personal work progresses',
    () async {
      await run((writer) async {
        expect(SyncOperationAdmission.hasOwner, isFalse);
        expect(await f.store.leaseRow('personal_sync'), isNull);
        expect(f.native.open, 0);
        expect(units.entered, 1);
        expect(
          units.ended,
          0,
          reason: 'original native unit owns actual HTTP lifetime',
        );
        final progressed = await SyncOperationAdmission.run(
          () async {
            await f.store.db.insert('probe', {'k': 'personal', 'v': '1'});
            return true;
          },
          false,
          openStore: () async => f.store,
        );
        expect(progressed, isTrue);
        await writer.atomic((tx) async {
          expect(SyncOperationAdmission.ownsCurrentSync, isTrue);
          expect(identical(AuthWriteContext.current!.executor, tx), isTrue);
          expect(await writer.currentInTx(tx), isTrue);
          await f.put(tx, 'shared');
        });
        expect(await f.store.leaseRow('personal_sync'), isNull);
        expect(f.native.open, 0);
      });
      expect(await f.keys, containsAll(['personal', 'shared']));
      expect(units.ended, 1);
    },
  );

  for (final change in [
    'work',
    'access',
    'auth',
    'binding',
    'local',
    'database',
  ]) {
    test(
      '$change changes during HTTP deny late writes with original evidence',
      () async {
        await run((writer) async {
          switch (change) {
            case 'work':
              await SyncOperationAdmission.cancelAll(f.store);
            case 'access':
              await f.store.setMeta('access_denial_revision_v1', '1');
            case 'auth':
              await f.store.db.update('auth_authority', {
                'auth_generation': 2,
              }, where: 'id=1');
            case 'binding':
              await f.store.db.update('context', {
                'writer_epoch': 2,
              }, where: 'id=1');
            case 'local':
              await f.store.setMeta('local_dataset_id', 'new-local');
            case 'database':
              await f.store.setMeta('db_incarnation', 'new-db');
          }
          await expectLater(
            writer.atomic((tx) => f.put(tx, 'late')),
            throwsA(isA<AuthFenceWait>()),
          );
        });
        expect(await f.keys, isEmpty);
        expect(f.native.begin, 0);
      },
    );
  }

  test(
    'before/after fixed revision checks roll back every action in original tx',
    () async {
      await run((writer) async {
        await expectLater(
          writer.atomic((tx) async {
            await f.put(tx, 'queue');
            await f.put(tx, 'ack');
            await f.store.setMeta('access_denial_revision_v1', 'changed', tx);
          }),
          throwsA(waitCode('access_denial_changed')),
        );
      });
      expect(await f.keys, isEmpty);
      expect(await f.store.meta('access_denial_revision_v1'), isNull);
      expect(f.native.end, 1);
    },
  );

  test(
    'each atomic obtains a new live admission; no stale AccountOpFence reuse',
    () async {
      await run((writer) async {
        final owners = <String>[];
        for (final key in ['one', 'two']) {
          await writer.atomic((tx) async {
            owners.add(
              (await f.store.leaseRow('personal_sync', tx))!['owner'] as String,
            );
            expect(await writer.currentInTx(tx), isTrue);
            await f.put(tx, key);
          });
          expect(SyncOperationAdmission.hasOwner, isFalse);
        }
        expect(owners.toSet(), hasLength(2));
      });
      expect(f.native.end, 2);
    },
  );

  test(
    'account-change owner busy unwinds original native attempt without waiting',
    () async {
      final otherEntered = Completer<void>(), releaseOther = Completer<void>();
      Future<void>? other;
      await expectLater(
        run((writer) async {
          // A separate zone represents the account-change owner which is draining
          // this native unit. It must not be waited on by writer.atomic().
          other = SyncOperationAdmission.runAccountChange<void>(
            (guard) async {
              otherEntered.complete();
              await releaseOther.future;
            },
            null,
            refreshScope: () async {},
            checkMemory: () {},
            openStore: () async => f.store,
          );
          await otherEntered.future;
          try {
            await writer.atomic((tx) => f.put(tx, 'late'));
          } finally {
            releaseOther.complete();
          }
        }),
        throwsA(
          isA<V3Failure>().having(
            (e) => e.code,
            'code',
            'normal_admission_busy',
          ),
        ),
      );
      await other;
      expect(units.ended, 1);
      expect(await f.keys, isEmpty);
      expect(f.native.begin, 0);
    },
  );

  test('busy persisted lease does not start a SQL permit', () async {
    await run((writer) async {
      await f.store.acquireLease(
        'personal_sync',
        'other-owner',
        const Duration(minutes: 1),
      );
      try {
        await expectLater(
          writer.atomic((tx) => f.put(tx, 'late')),
          throwsA(isA<V3Failure>()),
        );
      } finally {
        await f.store.releaseLease('personal_sync', 'other-owner');
      }
    });
    expect(f.native.begin, 0);
  });

  test('sharing denial before entry starts no native unit', () async {
    sharing = false;
    await expectLater(run((writer) async {}), throwsA(isA<V3Failure>()));
    expect(units.entered, 0);
    expect(f.native.begin, 0);
  });

  test('retired writer cannot mint another transaction', () async {
    late NormalProductAuthority old;
    await run((writer) async {
      old = writer;
    });
    await expectLater(
      old.atomic((tx) => f.put(tx, 'late')),
      throwsA(isA<V3Failure>()),
    );
    expect(f.native.begin, 0);
  });
}
