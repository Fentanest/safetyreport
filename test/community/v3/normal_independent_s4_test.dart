// Issue 63 S4 (independent V3 short write admission):
// Verifies ephemeral in-tx `personal_sync` lease mutual exclusion, rollback
// cleanup, same-isolate handoff for `runPersonal` and `runAccountChange`,
// `collectionZone == false`, FenceFacts open-window write-free invariant,
// in-tx contention counting, and differential equivalence against the legacy
// two-commit `SyncOperationAdmission.run` path.
import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/authorized_sql.dart' as auth;
import 'package:safetyreport/community/auth/fence_facts.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart'
    show
        AdmissionRefusalSource,
        AdmissionWorkEntry,
        ParticipationIssueRefusal,
        RuntimeDiagnostics;
import 'package:safetyreport/community/ownership/admission.dart'
    show ownershipUploadKey;
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/product_authority.dart'
    show NormalProductAuthority;
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common/sqflite_logger.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../auth/auth_fence_fixture.dart';
import '../ownership/support_summary_test.dart' show blocked;

class _Units implements AuthBusinessUnitProvider {
  _Units(this.port);
  final WritePort port;
  @override
  Future<T> withUnit<T>(
    String dbUuid,
    Future<T> Function(AuthExecutionContext) body,
  ) => AuthExecutionContext.run(port, body);
}

class _SessionReader implements auth.AuthSessionReader {
  @override
  Future<auth.AuthSessionIdentity?> readIdentity() async =>
      const auth.AuthSessionIdentity(owner: 'A', loginInstance: 'A-1');
}

bool _isSqlWrite(String sql) => RegExp(
  r'^\s*(INSERT|UPDATE|DELETE|REPLACE|CREATE|DROP)',
  caseSensitive: false,
).hasMatch(sql);

String _errorLabel(Object e) => switch (e) {
  V3Failure f => 'V3Failure:${f.code}',
  AuthFenceWait w => '${w.runtimeType}:${w.code}',
  SyncAdmissionDenied d => 'SyncAdmissionDenied:${d.reason.name}',
  StateError s => 'StateError:${s.message}',
  _ => e.runtimeType.toString(),
};

const _far = '2099-01-01T00:00:00.000Z';
const _past = '2000-01-01T00:00:00.000Z';

typedef _StateMutation = Future<void> Function(FenceFixture fx);

final _diffMutations = <String, _StateMutation>{
  'clean': (_) async {},
  'db-other': (fx) => fx.store.setMeta('db_incarnation', 'db-2'),
  'db-deleted': (fx) =>
      fx.store.db.delete('meta', where: "key='db_incarnation'"),
  'local-other': (fx) => fx.store.setMeta('local_dataset_id', 'other'),
  'generation': (fx) => fx.store.setMeta('work_generation', '1'),
  'access-revision': (fx) =>
      fx.store.setMeta('access_denial_revision_v1', '1'),
  'access-explicit': (fx) =>
      fx.store.setMeta('access_explicit_denial_v1', 'consent_revoked'),
  'ownership-blocked': (fx) => fx.store.setMeta(
    ownershipUploadKey('db-1', 'A'),
    jsonEncode(blocked()),
  ),
  'ownership-invalid': (fx) =>
      fx.store.setMeta(ownershipUploadKey('db-1', 'A'), '{bad'),
  'ownership-allowed-9': (fx) => fx.store.setMeta(
    ownershipUploadKey('db-1', 'A'),
    jsonEncode({
      'state': 'allowed',
      'reason': null,
      'inquiry_id': null,
      'revision': '9',
      'blocked_at': null,
    }),
  ),
  'context-binding': (fx) => fx.store.db.update('context', {
    'connection_id': 'connection-2',
    'writer_epoch': 2,
  }, where: 'id=1'),
  'context-inactive': (fx) => fx.store.db.update('context', {
    'state': 'inactive',
  }, where: 'id=1'),
  'auth-generation': (fx) => fx.store.db.update('auth_authority', {
    'auth_generation': 2,
  }, where: 'id=1'),
  'auth-owner': (fx) => fx.store.db.update('auth_authority', {
    'owner_id': 'B',
  }, where: 'id=1'),
  'auth-dropped': (fx) => fx.store.db.execute('DROP TABLE auth_authority'),
  'personal-other-live': (fx) => fx.store.db.insert('leases', {
    'name': 'personal_sync',
    'owner': 'other-engine',
    'until': _far,
  }, conflictAlgorithm: ConflictAlgorithm.replace),
  'personal-expired': (fx) => fx.store.db.insert('leases', {
    'name': 'personal_sync',
    'owner': 'other-engine',
    'until': _past,
  }, conflictAlgorithm: ConflictAlgorithm.replace),
  'personal-until-blob': (fx) => fx.store.db.rawInsert(
    "INSERT OR REPLACE INTO leases(name,owner,until) VALUES('personal_sync','other-engine',?)",
    [Uint8List.fromList([0])],
  ),
  'native-identity': (fx) async => fx.native.process = 'process-2',
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<void> seedNormalContext(FenceFixture fx) async {
    await fx.store.setMeta('local_dataset_id', 'local');
    await fx.store.setContext({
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
  }

  Future<FenceFixture> openReadyFixture({
    List<String>? windowWrites,
    void Function(SqfliteLoggerSqlEvent)? onSql,
  }) async {
    SharedPreferences.setMockInitialValues({'sharing_selected_v1': true});
    FlutterSecureStorage.setMockInitialValues({});
    final fx = FenceFixture();
    if (windowWrites != null || onSql != null) {
      fx.factory = DatabaseStorage.decorateFactory(
        databaseFactoryFfi,
        // Public test API pinned by pubspec.lock; observes open-window writes.
        // ignore: experimental_member_use
        (coordinated) => SqfliteDatabaseFactoryLogger(
          coordinated,
          options: SqfliteLoggerOptions(
            type: SqfliteDatabaseFactoryLoggerType.all,
            log: (e) {
              if (e is SqfliteLoggerSqlEvent) {
                onSql?.call(e);
                if (windowWrites != null &&
                    _isSqlWrite(e.sql) &&
                    FenceFacts.debugInOpenWindow) {
                  windowWrites.add(e.sql);
                }
              }
            },
          ),
        ),
      );
    }
    await fx.open();
    await seedNormalContext(fx);
    AuthCommitFenceBindings.businessUnits = _Units(fx.native);
    SyncOperationAdmission.ownershipSessionsForTest = _SessionReader();
    addTearDown(() async {
      NormalProductAuthority.debugUseLegacyIndependentAdmission = false;
      AuthCommitFenceBindings.businessUnits = null;
      SyncOperationAdmission.ownershipSessionsForTest = null;
      await fx.close();
    });
    return fx;
  }

  test(
    'S4 commits without leaving personal_sync lease, rejects participation inside tx, and never writes inside an open FenceFacts window',
    () async {
      final windowWrites = <String>[];
      final fx = await openReadyFixture(windowWrites: windowWrites);
      SyncSqlParticipation? issuedInside;
      ParticipationIssueRefusal? refusalInside;
      String? leaseOwnerDuringAction;

      await NormalProductAuthority.run<void>(
        store: fx.store,
        owner: 'A',
        readSession: fx.readSession,
        isSharingActive: () async => true,
        body: (authority) async {
          await authority.atomic((tx) async {
            issuedInside = SyncOperationAdmission.issueSqlParticipation();
            refusalInside = SyncOperationAdmission.participationIssueRefusal();
            leaseOwnerDuringAction =
                (await fx.store.leaseRow('personal_sync', tx))?['owner']
                    as String?;
            await fx.store.setMeta('s4_probe', 'ok', tx);
          });
        },
      );

      expect(await fx.store.meta('s4_probe'), 'ok');
      expect(leaseOwnerDuringAction, isNotNull);
      expect(leaseOwnerDuringAction, endsWith('-sql'));
      expect(await fx.store.leaseRow('personal_sync'), isNull);
      expect(SyncOperationAdmission.hasOwner, isFalse);
      expect(issuedInside, isNull, reason: 'short independent write is not a collector');
      expect(refusalInside, ParticipationIssueRefusal.notCollector);
      expect(windowWrites, isEmpty, reason: 'onTxEnter/onTxExit stay outside FenceFacts windows');
      expect(fx.native.open, 0);
    },
  );

  test(
    'S4 holder diagnostics report sharedWork (never accountChange) to concurrent callers',
    () async {
      final fx = await openReadyFixture();
      final entered = Completer<void>();
      final release = Completer<void>();

      final s4Future = NormalProductAuthority.run<void>(
        store: fx.store,
        owner: 'A',
        readSession: fx.readSession,
        isSharingActive: () async => true,
        body: (authority) => authority.atomic((tx) async {
          entered.complete();
          await release.future;
        }),
      );
      await entered.future;

      final active = SyncOperationAdmission.diagnosticActiveOwner();
      expect(active, isNotNull);
      expect(active!.entry, AdmissionWorkEntry.sharedWork);
      expect(active.shortSql, isTrue);

      SyncAdmissionBusyFacts? concurrentFacts;
      final refused = await SyncOperationAdmission.run<String>(
        () async => 'ran',
        'busy',
        openStore: () async => fx.store,
        onBusy: (facts) => concurrentFacts = facts,
      );
      release.complete();
      await s4Future;

      expect(refused, 'busy');
      expect(concurrentFacts, isNotNull);
      expect(concurrentFacts!.refusal, AdmissionRefusalSource.activeOwner);
      expect(concurrentFacts!.entry, AdmissionWorkEntry.sharedWork);
      expect(concurrentFacts!.shortSql, isTrue);
    },
  );

  test(
    'removal control: S4 uses 1 write commit per independent atomic whereas legacy uses 3',
    () async {
      Future<int> countWriteCommits({required bool legacy}) async {
        var counting = false;
        var inTx = false;
        var currentTxWrote = false;
        var writeCommits = 0;
        final fx = await openReadyFixture(
          onSql: (e) {
            if (!counting) return;
            final upper = e.sql.trim().toUpperCase();
            if (upper.startsWith('BEGIN')) {
              inTx = true;
              currentTxWrote = false;
            } else if (upper.startsWith('COMMIT') || upper.startsWith('ROLLBACK')) {
              if (currentTxWrote) writeCommits++;
              inTx = false;
              currentTxWrote = false;
            } else if (_isSqlWrite(e.sql)) {
              if (inTx) {
                currentTxWrote = true;
              } else {
                // Autocommit write (e.g. legacy releaseLease outside a tx).
                writeCommits++;
              }
            }
          },
        );
        NormalProductAuthority.debugUseLegacyIndependentAdmission = legacy;
        try {
          await NormalProductAuthority.run<void>(
            store: fx.store,
            owner: 'A',
            readSession: fx.readSession,
            isSharingActive: () async => true,
            body: (authority) async {
              counting = true;
              await authority.atomic((tx) async {
                await fx.store.setMeta('s4_tx_count', '1', tx);
              });
              counting = false;
            },
          );
        } finally {
          NormalProductAuthority.debugUseLegacyIndependentAdmission = false;
        }
        return writeCommits;
      }

      final s4WriteCommits = await countWriteCommits(legacy: false);
      final legacyWriteCommits = await countWriteCommits(legacy: true);
      expect(
        s4WriteCommits,
        1,
        reason: 'S4 folds lease acquire+release into the single write tx',
      );
      expect(
        legacyWriteCommits,
        3,
        reason:
            'legacy runs separate acquire tx + action tx + autocommit release',
      );
    },
  );

  test(
    'S4 rollback on action failure leaves no personal_sync lease and clears memory owner',
    () async {
      final windowWrites = <String>[];
      final fx = await openReadyFixture(windowWrites: windowWrites);

      await expectLater(
        () => NormalProductAuthority.run<void>(
          store: fx.store,
          owner: 'A',
          readSession: fx.readSession,
          isSharingActive: () async => true,
          body: (authority) => authority.atomic((tx) async {
            await fx.store.setMeta('s4_rolled_back', 'dirty', tx);
            throw StateError('boom_inside_s4');
          }),
        ),
        throwsA(isA<StateError>()),
      );

      expect(await fx.store.meta('s4_rolled_back'), isNull);
      expect(await fx.store.leaseRow('personal_sync'), isNull);
      expect(SyncOperationAdmission.hasOwner, isFalse);
      expect(windowWrites, isEmpty);
      expect(fx.native.open, 0);
    },
  );

  test(
    'S4 in-tx personal_sync contention rolls back with normal_admission_busy, logs personalSyncLeaseInTx, preserves holder lease, and increments debugInTxBusyCount',
    () async {
      final windowWrites = <String>[];
      final fx = await openReadyFixture(windowWrites: windowWrites);
      SyncOperationAdmission.debugInTxBusyCount = 0;
      final lines = <String>[];
      RuntimeDiagnostics.enabled = true;
      RuntimeDiagnostics.sink = lines.add;
      RuntimeDiagnostics.resetUploadStallsForTest();
      addTearDown(() {
        RuntimeDiagnostics.sink = null;
        RuntimeDiagnostics.resetUploadStallsForTest();
      });

      // Simulate a cross-isolate collector inserting a live personal_sync lease
      // AFTER pre-checks but BEFORE the exclusive write transaction begins
      // (race window during native beginWrite/enterWrite).
      var injected = false;
      final port = _HookedWritePort(
        onBeginWrite: () async {
          if (!injected) {
            injected = true;
            await fx.store.db.insert('leases', {
              'name': 'personal_sync',
              'owner': 'other-isolate-collector',
              'until': _far,
            }, conflictAlgorithm: ConflictAlgorithm.replace);
          }
        },
      );
      AuthCommitFenceBindings.businessUnits = _Units(port);

      var actionRan = false;
      await expectLater(
        () => NormalProductAuthority.run<void>(
          store: fx.store,
          owner: 'A',
          readSession: fx.readSession,
          isSharingActive: () async => true,
          body: (authority) => authority.atomic((tx) async {
            actionRan = true;
            await fx.store.setMeta('s4_raced', 'should_not_commit', tx);
          }),
        ),
        throwsA(
          isA<V3Failure>().having((e) => e.code, 'code', 'normal_admission_busy'),
        ),
      );

      expect(actionRan, isFalse);
      expect(await fx.store.meta('s4_raced'), isNull);
      expect(
        (await fx.store.leaseRow('personal_sync'))?['owner'],
        'other-isolate-collector',
      );
      expect(SyncOperationAdmission.debugInTxBusyCount, 1);
      expect(SyncOperationAdmission.hasOwner, isFalse);
      expect(windowWrites, isEmpty);
      expect(port.open, 0);

      final stalls = lines
          .where((l) => l.startsWith('SR_U2 '))
          .map(
            (l) => (jsonDecode(l.substring('SR_U2 '.length)) as Map)
                .cast<String, Object?>(),
          )
          .where((r) => r['event'] == 'uploadStall')
          .toList();
      expect(stalls, hasLength(1));
      expect(stalls.single['code'], 'normal_admission_busy');
      expect(stalls.single['refusal'], 'personalSyncLeaseInTx');
      expect(stalls.single['holder_dead'], isFalse);
    },
  );

  test(
    'separate isolate runAccountChange waits on SQLite write lock during S4 and succeeds without false busy or -sql lease visibility',
    () async {
      final fx = await openReadyFixture();
      final dbPath = fx.store.db.path;
      final scopeRoot = fx.dir.path;
      final entered = Completer<void>();
      final release = Completer<void>();

      // Spawn a genuine second Dart isolate and open its CommunityStore BEFORE
      // S4 acquires the exclusive write tx (so CommunityStore.open's WAL/pragma
      // setup does not deadlock on S4's paused tx).
      final ready = ReceivePort();
      final resultPort = ReceivePort();
      await Isolate.spawn(
        _runAccountChangeInSeparateIsolate,
        (
          dbPath: dbPath,
          scopeRoot: scopeRoot,
          readyPort: ready.sendPort,
          resultPort: resultPort.sendPort,
        ),
      );
      final goPort = (await ready.first) as SendPort;
      ready.close();

      final s4Future = NormalProductAuthority.run<void>(
        store: fx.store,
        owner: 'A',
        readSession: fx.readSession,
        isSharingActive: () async => true,
        body: (authority) => authority.atomic((tx) async {
          await fx.store.setMeta('s4_cross_isolate', 'written', tx);
          entered.complete();
          await release.future;
        }),
      );
      await entered.future;

      // Signal the second isolate to call real runAccountChange while S4 holds
      // the exclusive write tx, wait briefly so it hits SQLite's write lock,
      // then commit S4. It must wake up cleanly and succeed without false busy.
      goPort.send(true);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      release.complete();

      await s4Future;
      final cross =
          (await resultPort.first) as ({String result, String? probe, String? error});
      resultPort.close();

      expect(cross.error, isNull, reason: 'separate isolate error: ${cross.error}');
      expect(
        cross.result,
        'account_change_ok',
        reason:
            'S4 never commits its -sql lease row, so another isolate waits on SQLite lock and acquires cleanly without false busy',
      );
      expect(cross.probe, 'written');
      expect(await fx.store.leaseRow('personal_sync'), isNull);
    },
  );

  test(
    'same-isolate runPersonal and runAccountChange each wait on S4 holder.done and proceed without false busy',
    () async {
      final fx = await openReadyFixture();

      // 1. runPersonal waits on S4 holder.done and hands off cleanly.
      final entered1 = Completer<void>();
      final release1 = Completer<void>();
      final s4Future1 = NormalProductAuthority.run<void>(
        store: fx.store,
        owner: 'A',
        readSession: fx.readSession,
        isSharingActive: () async => true,
        body: (authority) => authority.atomic((tx) async {
          await fx.store.setMeta('s4_handoff_personal', '1', tx);
          entered1.complete();
          await release1.future;
        }),
      );
      await entered1.future;
      expect(SyncOperationAdmission.hasOwner, isTrue);

      final personalFuture = SyncOperationAdmission.runPersonal<String>(
        () async => 'personal_ok',
        'busy',
        openStore: () async => fx.store,
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      release1.complete();
      await s4Future1;
      expect(await personalFuture, 'personal_ok');
      expect(await fx.store.meta('s4_handoff_personal'), '1');
      expect(await fx.store.leaseRow('personal_sync'), isNull);
      expect(SyncOperationAdmission.hasOwner, isFalse);

      // 2. runAccountChange waits on S4 holder.done and hands off cleanly.
      final entered2 = Completer<void>();
      final release2 = Completer<void>();
      final s4Future2 = NormalProductAuthority.run<void>(
        store: fx.store,
        owner: 'A',
        readSession: fx.readSession,
        isSharingActive: () async => true,
        body: (authority) => authority.atomic((tx) async {
          await fx.store.setMeta('s4_handoff_account', '1', tx);
          entered2.complete();
          await release2.future;
        }),
      );
      await entered2.future;
      expect(SyncOperationAdmission.hasOwner, isTrue);

      final accountChangeFuture = SyncOperationAdmission.runAccountChange<String>(
        (_) async => 'account_change_ok',
        'busy',
        refreshScope: () async {},
        checkMemory: () {},
        openStore: () async => fx.store,
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      release2.complete();
      await s4Future2;
      expect(await accountChangeFuture, 'account_change_ok');
      expect(await fx.store.meta('s4_handoff_account'), '1');
      expect(await fx.store.leaseRow('personal_sync'), isNull);
      expect(SyncOperationAdmission.hasOwner, isFalse);
    },
  );

  test(
    'differential equivalence: S4 matches legacy two-commit SyncOperationAdmission.run across all state mutations',
    () async {
      Future<Map<String, Object?>> runOne(
        String name,
        _StateMutation mutate, {
        required bool legacy,
      }) async {
        final windowWrites = <String>[];
        SharedPreferences.setMockInitialValues({'sharing_selected_v1': true});
        FlutterSecureStorage.setMockInitialValues({});
        final fx = FenceFixture()
          ..factory = DatabaseStorage.decorateFactory(
            databaseFactoryFfi,
            // ignore: experimental_member_use
            (coordinated) => SqfliteDatabaseFactoryLogger(
              coordinated,
              options: SqfliteLoggerOptions(
                type: SqfliteDatabaseFactoryLoggerType.all,
                log: (e) {
                  if (e is SqfliteLoggerSqlEvent &&
                      _isSqlWrite(e.sql) &&
                      FenceFacts.debugInOpenWindow) {
                    windowWrites.add(e.sql);
                  }
                },
              ),
            ),
          );
        await fx.open();
        await seedNormalContext(fx);
        AuthCommitFenceBindings.businessUnits = _Units(fx.native);
        SyncOperationAdmission.ownershipSessionsForTest = _SessionReader();
        NormalProductAuthority.debugUseLegacyIndependentAdmission = legacy;
        var outcome = 'ok';
        try {
          await NormalProductAuthority.run<void>(
            store: fx.store,
            owner: 'A',
            readSession: fx.readSession,
            isSharingActive: () async => true,
            body: (authority) async {
              await mutate(fx);
              await authority.atomic((tx) async {
                await fx.store.setMeta('diff_probe', 'written', tx);
              });
            },
          );
        } catch (e) {
          outcome = _errorLabel(e);
        } finally {
          NormalProductAuthority.debugUseLegacyIndependentAdmission = false;
          AuthCommitFenceBindings.businessUnits = null;
          SyncOperationAdmission.ownershipSessionsForTest = null;
        }
        final written = await fx.store.meta('diff_probe');
        // Read the raw row: this probe reports the stored state even when the
        // row is malformed (leaseRow now fails closed on such a row).
        final leaseRows = await fx.store.db.rawQuery(
          "SELECT owner FROM leases WHERE name='personal_sync'",
        );
        final leaseAfter = leaseRows.isEmpty ? null : leaseRows.single;
        final hasOwnerAfter = SyncOperationAdmission.hasOwner;
        final mismatchReported = fx.native.dbObservations.length;
        final openPermits = fx.native.open;
        await fx.close();
        expect(windowWrites, isEmpty, reason: '$name legacy=$legacy');
        return {
          'outcome': outcome,
          'written': written,
          'leaseOwnerAfter': leaseAfter?['owner'],
          'hasOwnerAfter': hasOwnerAfter,
          'mismatchReported': mismatchReported,
          'openPermits': openPermits,
        };
      }

      for (final entry in _diffMutations.entries) {
        final legacyRes = await runOne(entry.key, entry.value, legacy: true);
        final s4Res = await runOne(entry.key, entry.value, legacy: false);
        expect(
          s4Res,
          legacyRes,
          reason: 'S4 must match legacy _run on mutation=${entry.key}',
        );
      }
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'in-flight beginWrite race differential: S4 enforces identical security denials after pre-check and improves personal_sync contention outcomes',
    () async {
      Future<Map<String, Object?>> runInFlight(
        String name,
        _StateMutation mutate, {
        required bool legacy,
      }) async {
        final windowWrites = <String>[];
        SharedPreferences.setMockInitialValues({'sharing_selected_v1': true});
        FlutterSecureStorage.setMockInitialValues({});
        final fx = FenceFixture()
          ..factory = DatabaseStorage.decorateFactory(
            databaseFactoryFfi,
            // ignore: experimental_member_use
            (coordinated) => SqfliteDatabaseFactoryLogger(
              coordinated,
              options: SqfliteLoggerOptions(
                type: SqfliteDatabaseFactoryLoggerType.all,
                log: (e) {
                  if (e is SqfliteLoggerSqlEvent &&
                      _isSqlWrite(e.sql) &&
                      FenceFacts.debugInOpenWindow) {
                    windowWrites.add(e.sql);
                  }
                },
              ),
            ),
          );
        await fx.open();
        await seedNormalContext(fx);
        var injected = false;
        late _HookedWritePort hooked;
        hooked = _HookedWritePort(
          onBeginWrite: () async {
            if (!injected) {
              injected = true;
              if (name == 'native-identity') {
                hooked.process = 'process-2';
              } else {
                await mutate(fx);
              }
            }
          },
        );
        AuthCommitFenceBindings.businessUnits = _Units(hooked);
        SyncOperationAdmission.ownershipSessionsForTest = _SessionReader();
        NormalProductAuthority.debugUseLegacyIndependentAdmission = legacy;
        var outcome = 'ok';
        try {
          await NormalProductAuthority.run<void>(
            store: fx.store,
            owner: 'A',
            readSession: fx.readSession,
            isSharingActive: () async => true,
            body: (authority) async {
              await authority.atomic((tx) async {
                await fx.store.setMeta('race_probe', 'written', tx);
              });
            },
          );
        } catch (e) {
          outcome = _errorLabel(e);
        } finally {
          NormalProductAuthority.debugUseLegacyIndependentAdmission = false;
          AuthCommitFenceBindings.businessUnits = null;
          SyncOperationAdmission.ownershipSessionsForTest = null;
        }
        final written = await fx.store.meta('race_probe');
        final leaseRows = await fx.store.db.rawQuery(
          "SELECT owner FROM leases WHERE name='personal_sync'",
        );
        final leaseAfter = leaseRows.isEmpty ? null : leaseRows.single;
        final hasOwnerAfter = SyncOperationAdmission.hasOwner;
        final openPermits = hooked.open;
        await fx.close();
        expect(windowWrites, isEmpty, reason: 'in-flight $name legacy=$legacy');
        return {
          'outcome': outcome,
          'written': written,
          'leaseOwnerAfter': leaseAfter?['owner'],
          'hasOwnerAfter': hasOwnerAfter,
          'openPermits': openPermits,
        };
      }

      for (final entry in _diffMutations.entries) {
        final name = entry.key;
        final legacyRes = await runInFlight(name, entry.value, legacy: true);
        final s4Res = await runInFlight(name, entry.value, legacy: false);
        if (name == 'personal-other-live') {
          expect(s4Res['outcome'], 'V3Failure:normal_admission_busy');
          expect(s4Res['written'], isNull);
          expect(s4Res['leaseOwnerAfter'], 'other-engine');
          expect(s4Res['hasOwnerAfter'], isFalse);
          expect(s4Res['openPermits'], 0);
        } else if (name == 'personal-expired') {
          expect(s4Res['outcome'], 'ok');
          expect(s4Res['written'], 'written');
          expect(s4Res['leaseOwnerAfter'], isNull);
          expect(s4Res['hasOwnerAfter'], isFalse);
          expect(s4Res['openPermits'], 0);
        } else if (name == 'personal-until-blob') {
          // Unknown lease row shapes are refused, never read as held or as no
          // lease. S4's typed read names the malformed row; the legacy
          // two-commit admission first judges ownership with the SQLite text
          // comparison and reports the row as not owned.
          expect(s4Res['outcome'], 'StateError:lease_row_malformed');
          expect(legacyRes['outcome'], 'StateError:sync_ownership_lost');
          for (final refused in [s4Res, legacyRes]) {
            expect(refused['written'], isNull);
            expect(refused['leaseOwnerAfter'], 'other-engine');
            expect(refused['hasOwnerAfter'], isFalse);
            expect(refused['openPermits'], 0);
          }
        } else {
          expect(
            s4Res,
            legacyRes,
            reason: 'in-flight beginWrite race parity for mutation=$name',
          );
        }
      }
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}

class _HookedWritePort extends WritePort {
  _HookedWritePort({required this.onBeginWrite});
  final Future<void> Function() onBeginWrite;
  @override
  Future<AuthPermitReservation> beginWrite() async {
    await onBeginWrite();
    return super.beginWrite();
  }
}

Future<void> _runAccountChangeInSeparateIsolate(
  ({
    String dbPath,
    String scopeRoot,
    SendPort readyPort,
    SendPort resultPort,
  })
  args,
) async {
  sqfliteFfiInit();
  final go = ReceivePort();
  CommunityStore? store;
  try {
    store = await CommunityStore.open(
      path: args.dbPath,
      factory: databaseFactoryFfi,
      scopeRoot: args.scopeRoot,
    );
    args.readyPort.send(go.sendPort);
    await go.first;
    final res = await SyncOperationAdmission.runAccountChange<String>(
      (_) async => 'account_change_ok',
      'busy',
      refreshScope: () async {},
      checkMemory: () {},
      openStore: () async => store!,
    );
    final probe = await store.meta('s4_cross_isolate');
    args.resultPort.send((result: res, probe: probe, error: null));
  } catch (e) {
    args.resultPort.send((result: 'error', probe: null, error: e.toString()));
  } finally {
    go.close();
    await store?.db.close();
  }
}
