import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/authorized_sql.dart' as auth;
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/ownership/admission.dart';
import 'package:safetyreport/community/v3/product_authority.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';

import '../auth/auth_fence_fixture.dart';

class _Units implements AuthBusinessUnitProvider {
  _Units(this.fixture);
  final FenceFixture fixture;
  int entered = 0, ended = 0;
  bool collectorOwner = false;
  @override
  Future<T> withUnit<T>(
    String dbUuid,
    Future<T> Function(AuthExecutionContext) body,
  ) async {
    if (collectorOwner) {
      expect(SyncOperationAdmission.hasOwner, isTrue);
      expect(SyncOperationAdmission.ownsCurrentSync, isFalse);
    } else {
      expect(SyncOperationAdmission.hasOwner, isFalse);
    }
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

  test('malformed personal_sync row fails closed before any permit', () async {
    await run((writer) async {
      await f.store.db.rawInsert(
        "INSERT OR REPLACE INTO leases(name,owner,until) "
        "VALUES('personal_sync','other-engine',?)",
        [Uint8List.fromList([0])],
      );
      final malformed = throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          'lease_row_malformed',
        ),
      );
      await expectLater(
        writer.atomic((tx) => f.put(tx, 'late')),
        malformed,
      );
      await expectLater(
        writer.verifyRead((tx) async => writer.currentInTx(tx)),
        malformed,
      );
    });
    expect(await f.keys, isEmpty);
    expect(f.native.begin, 0);
    expect(units.ended, 1);
    final row = (await f.store.db.rawQuery(
      "SELECT owner, until FROM leases WHERE name='personal_sync'",
    )).single;
    expect(row['owner'], 'other-engine');
    expect(row['until'], isA<Uint8List>());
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
  Future<T> participate<T>(
    SyncSqlParticipation capability,
    Future<T> Function(NormalProductAuthority) body,
  ) => NormalProductAuthority.run(
    store: f.store,
    owner: 'A',
    readSession: f.readSession,
    isSharingActive: () async => sharing,
    participation: capability,
    body: body,
  );
  Future<T?> collect<T>(Future<T> Function() body) =>
      SyncOperationAdmission.runPersonal<T?>(
        body,
        null,
        openStore: () async => f.store,
      );

  test(
    'collector SQL participation allows JSON upload while collection continues',
    () async {
      units.collectorOwner = true;
      await collect(() async {
        final cap = SyncOperationAdmission.issueSqlParticipation()!;
        final originalLease = (await f.store.leaseRow(
          'personal_sync',
        ))!['owner'];
        final httpStarted = Completer<void>(), rawResponse = Completer<void>();
        final upload = participate(cap, (writer) async {
          expect(SyncOperationAdmission.ownsCurrentSync, isFalse);
          await writer.atomic((tx) async {
            expect(await writer.currentInTx(tx), isTrue);
            expect(
              (await f.store.leaseRow('personal_sync', tx))!['owner'],
              originalLease,
            );
            await f.put(tx, 'upload-first');
          });
          httpStarted.complete();
          await rawResponse.future;
          await writer.atomic((tx) => f.put(tx, 'upload-second'));
        });
        await httpStarted.future;
        try {
          expect(f.native.open, 0);
          expect(units.ended, 0);
          expect(SyncOperationAdmission.ownsCurrentSync, isTrue);
          // Same original collector can save its NEXT result before HTTP settles.
          await SyncOperationAdmission.checkOwnership();
          await f.store.transaction((tx) => f.put(tx, 'collector-next'));
          expect(
            (await f.store.leaseRow('personal_sync'))!['owner'],
            originalLease,
          );
          expect(await f.keys, containsAll(['upload-first', 'collector-next']));
        } finally {
          rawResponse.complete();
        }
        await upload;
        expect(cap.isLive, isTrue);
        expect(
          (await f.store.leaseRow('personal_sync'))!['owner'],
          originalLease,
        );
      });
      expect(await f.store.leaseRow('personal_sync'), isNull);
      expect(
        await f.keys,
        containsAll(['upload-first', 'upload-second', 'collector-next']),
      );
      expect(units.entered, 1);
      expect(units.ended, 1);
      expect(f.native.begin, 2);
      expect(f.native.end, 2);
    },
  );

  test(
    'collector seal does not join HTTP; stale late SQL has no fresh admission fallback',
    () async {
      units.collectorOwner = true;
      final started = Completer<void>(), raw = Completer<void>();
      late Future<void> upload;
      late Future<void> failed;
      await collect(() async {
        final cap = SyncOperationAdmission.issueSqlParticipation()!;
        upload = participate(cap, (writer) async {
          started.complete();
          await raw.future;
          await writer.atomic((tx) => f.put(tx, 'late'));
        });
        failed = expectLater(upload, throwsStateError);
        await started.future;
      }); // Finishes without raw completing; no HTTP join in personal owner.
      try {
        expect(units.ended, 0);
        expect(await f.store.leaseRow('personal_sync'), isNull);
        expect(SyncOperationAdmission.hasOwner, isFalse);
      } finally {
        raw.complete();
      }
      await failed;
      expect(await f.keys, isEmpty);
      expect(f.native.begin, 0);
      expect(units.ended, 1);
    },
  );

  test(
    'participant SQL preserves original uploader AuthExecutionContext zone',
    () async {
      await AuthExecutionContext.run(f.native, (original) async {
        await collect(() async {
          final cap = SyncOperationAdmission.issueSqlParticipation()!;
          await participate(cap, (writer) async {
            expect(identical(AuthExecutionContext.current, original), isTrue);
            expect(SyncOperationAdmission.ownsCurrentSync, isFalse);
            await writer.atomic((tx) async {
              expect(identical(AuthExecutionContext.current, original), isTrue);
              expect(SyncOperationAdmission.ownsCurrentSync, isTrue);
              await f.put(tx, 'original-unit');
            });
          });
        });
      });
      expect(units.entered, 0);
      expect(await f.keys, ['original-unit']);
    },
  );

  for (final changed in ['work', 'access', 'binding']) {
    test('participant keeps original $changed evidence across HTTP', () async {
      units.collectorOwner = true;
      await collect(() async {
        final cap = SyncOperationAdmission.issueSqlParticipation()!;
        await participate(cap, (writer) async {
          switch (changed) {
            case 'work':
              await f.store.setMeta('work_generation', '2');
            case 'access':
              await f.store.setMeta('access_denial_revision_v1', '2');
            case 'binding':
              await f.store.db.update('context', {
                'writer_epoch': 2,
              }, where: 'id=1');
          }
          await expectLater(
            writer.atomic((tx) => f.put(tx, 'late')),
            throwsA(isA<AuthFenceWait>()),
          );
        });
      });
      expect(await f.keys, isEmpty);
      expect(f.native.begin, 0);
    });
  }

  test(
    'participant after-check rollback preserves collector and original transaction',
    () async {
      units.collectorOwner = true;
      await collect(() async {
        final cap = SyncOperationAdmission.issueSqlParticipation()!;
        await participate(cap, (writer) async {
          await expectLater(
            writer.atomic((tx) async {
              await f.put(tx, 'queue');
              await f.store.setMeta('access_denial_revision_v1', '2', tx);
            }),
            throwsStateError,
          );
          expect(await f.store.meta('access_denial_revision_v1'), isNull);
          expect(cap.isLive, isTrue);
          await writer.atomic((tx) => f.put(tx, 'after-rollback'));
        });
      });
      expect(await f.keys, ['after-rollback']);
    },
  );
  test(
    'collector closing during session capture starts no uploader body',
    () async {
      units.collectorOwner = true;
      final reading = Completer<void>(), release = Completer<void>();
      late Future<void> failed;
      var bodies = 0;
      await collect(() async {
        final cap = SyncOperationAdmission.issueSqlParticipation()!;
        final upload = NormalProductAuthority.run<void>(
          store: f.store,
          owner: 'A',
          participation: cap,
          isSharingActive: () async => sharing,
          readSession: () async {
            reading.complete();
            await release.future;
            return f.readSession();
          },
          body: (writer) async {
            bodies++;
          },
        );
        failed = expectLater(upload, throwsStateError);
        await reading.future;
      });
      release.complete();
      await failed;
      expect(bodies, 0);
      expect(f.native.begin, 0);
      expect(units.ended, 1);
    },
  );
  test(
    'D220 personal collector continues but its SQL participant cannot bypass a sharing ownership hold',
    () async {
      units.collectorOwner = true;
      await f.store.setMeta(
        ownershipUploadKey('db-1', 'A'),
        jsonEncode({
          'state': 'blocked',
          'reason': 'ownership_conflict',
          'inquiry_id': 'OB1-${'A' * 26}',
          'revision': '1',
          'blocked_at': '2026-11-14T00:00:00Z',
        }),
      );
      var personal = 0, bodies = 0;
      await collect(() async {
        personal++;
        final cap = SyncOperationAdmission.issueSqlParticipation()!;
        await expectLater(
          participate(cap, (writer) async {
            bodies++;
          }),
          throwsA(isA<SyncAdmissionDenied>()),
        );
        expect(cap.isLive, isTrue);
        await SyncOperationAdmission.checkOwnership();
        personal++;
      });
      expect(personal, 2);
      expect(bodies, 0);
      expect(units.entered, 0);
    },
  );
  test(
    'D220 sharing hold that arrives during HTTP blocks only the late shared transaction',
    () async {
      units.collectorOwner = true;
      await collect(() async {
        final cap = SyncOperationAdmission.issueSqlParticipation()!;
        await participate(cap, (writer) async {
          await f.store.setMeta(
            ownershipUploadKey('db-1', 'A'),
            jsonEncode({
              'state': 'blocked',
              'reason': 'ownership_conflict',
              'inquiry_id': 'OB1-${'A' * 26}',
              'revision': '2',
              'blocked_at': '2026-11-14T00:00:00Z',
            }),
          );
          await expectLater(
            writer.atomic((tx) => f.put(tx, 'late-shared')),
            throwsA(isA<SyncAdmissionDenied>()),
          );
        });
        await SyncOperationAdmission.checkOwnership();
        await f.store.db.insert('probe', {'k': 'personal-continues', 'v': '1'});
      });
      expect(await f.keys, ['personal-continues']);
      expect(f.native.begin, 0);
    },
  );

  // 총괄 결정 ④: 같은 작업의 자기 소유권 쓰기(소유권 gate의 SQL은 이 작업의
  // atomic 안에서 돈다)는 그 트랜잭션 안에서 원자적으로 기준값이 되고, 남이 바꾼
  // 값(차단이든 허용이든)은 계속 잡힌다. 기준 갱신은 커밋된 쓰기에서만 일어난다.
  group('ownership fence and the operation\'s own control publication', () {
    String control(String state, String revision) => jsonEncode({
      'state': state,
      'reason': state == 'blocked' ? 'ownership_conflict' : null,
      'inquiry_id': state == 'blocked' ? 'OB1-${'A' * 26}' : null,
      'revision': revision,
      'blocked_at': state == 'blocked' ? '2026-11-14T00:00:00Z' : null,
    });
    final key = ownershipUploadKey('db-1', 'A');

    test(
      'first snapshot applied by its own write completes the same run',
      () async {
        await run((writer) async {
          await writer.atomic((tx) async {
            // The gate's _accept inside this operation's atomic.
            await f.store.setMeta(key, control('allowed', '3'), tx);
          });
          await writer.atomic((tx) => f.put(tx, 'after-own-snapshot'));
          await writer.atomic((tx) async {
            expect(await writer.currentInTx(tx), isTrue);
            await f.store.setMeta(key, control('allowed', '4'), tx);
            await f.put(tx, 'second-own-refresh');
          });
          await writer.atomic((tx) => f.put(tx, 'after-second'));
        });
        expect(
          await f.keys,
          containsAll([
            'after-own-snapshot',
            'second-own-refresh',
            'after-second',
          ]),
        );
      },
    );

    test(
      'another writer\'s allowed change between transactions still stops it',
      () async {
        await f.store.setMeta(key, control('allowed', '1'));
        await run((writer) async {
          await writer.atomic((tx) => f.put(tx, 'before'));
          await f.store.setMeta(key, control('allowed', '2'));
          await expectLater(
            writer.atomic((tx) => f.put(tx, 'after-foreign-allowed')),
            throwsA(
              isA<AuthFenceWait>().having(
                (e) => e.code,
                'code',
                'ownership_control_changed',
              ),
            ),
          );
        });
        expect(await f.keys, isNot(contains('after-foreign-allowed')));
      },
    );

    test(
      'another writer\'s block between transactions still stops it',
      () async {
        await run((writer) async {
          await writer.atomic((tx) async {
            await f.store.setMeta(key, control('allowed', '1'), tx);
          });
          await f.store.setMeta(key, control('blocked', '2'));
          await expectLater(
            writer.atomic((tx) => f.put(tx, 'after-foreign-block')),
            throwsA(isA<SyncAdmissionDenied>()),
          );
        });
        expect(await f.keys, isNot(contains('after-foreign-block')));
      },
    );

    test(
      'an own write that rolls back never becomes the expected value',
      () async {
        await f.store.setMeta(key, control('allowed', '1'));
        await run((writer) async {
          await expectLater(
            writer.atomic((tx) async {
              await f.store.setMeta(key, control('allowed', '5'), tx);
              throw StateError('rolled_back_after_own_write');
            }),
            throwsStateError,
          );
          // DB still holds revision 1 = the original expected value.
          await writer.atomic((tx) => f.put(tx, 'after-rollback'));
        });
        expect(await f.keys, contains('after-rollback'));
      },
    );
  });
}
