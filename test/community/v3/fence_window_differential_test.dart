// Upload cost fix S1 (D310): the same-instant fence windows must decide exactly
// like direct reads. Each random state is run twice — windows off (every fence
// read goes to the DB, the behaviour before S1) and windows on — and the whole
// atomic() (= one withAuthWrite: start check, before, action, after, end check)
// must give the same result, DB effect, native calls and collector liveness.
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/fence_facts.dart';
import 'package:safetyreport/community/ownership/admission.dart'
    show ownershipUploadKey;
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/normal_writer.dart';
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

/// One fact change applied after the writer captured its original operation.
typedef _Mutation = Future<void> Function(FenceFixture fx, _Memory memory);

class _Memory {
  bool stop = false;
}

const _far = '2099-01-01T00:00:00.000Z';
const _past = '2000-01-01T00:00:00.000Z';

final _mutations = <String, _Mutation>{
  'db-other': (fx, _) => fx.store.setMeta('db_incarnation', 'db-2'),
  'db-deleted': (fx, _) =>
      fx.store.db.delete('meta', where: "key='db_incarnation'"),
  'db-empty': (fx, _) => fx.store.setMeta('db_incarnation', ''),
  'local-other': (fx, _) => fx.store.setMeta('local_dataset_id', 'other'),
  'local-deleted': (fx, _) =>
      fx.store.db.delete('meta', where: "key='local_dataset_id'"),
  'generation': (fx, _) => fx.store.setMeta('work_generation', '1'),
  'access-revision': (fx, _) =>
      fx.store.setMeta('access_denial_revision_v1', '1'),
  'access-explicit': (fx, _) =>
      fx.store.setMeta('access_explicit_denial_v1', 'consent_revoked'),
  'ownership-blocked': (fx, _) => fx.store.setMeta(
    ownershipUploadKey('db-1', 'A'),
    jsonEncode(blocked()),
  ),
  'ownership-invalid': (fx, _) =>
      fx.store.setMeta(ownershipUploadKey('db-1', 'A'), '{bad'),
  'ownership-allowed-9': (fx, _) => fx.store.setMeta(
    ownershipUploadKey('db-1', 'A'),
    jsonEncode({
      'state': 'allowed',
      'reason': null,
      'inquiry_id': null,
      'revision': '9',
      'blocked_at': null,
    }),
  ),
  'context-binding': (fx, _) => fx.store.db.update('context', {
    'connection_id': 'connection-2',
    'writer_epoch': 2,
  }, where: 'id=1'),
  'context-inactive': (fx, _) => fx.store.db.update('context', {
    'state': 'inactive',
  }, where: 'id=1'),
  'context-deleted': (fx, _) => fx.store.db.delete('context'),
  'context-extra-column': (fx, _) => fx.store.db.update('context', {
    'verified_at': '2026-11-17T00:00:00Z',
  }, where: 'id=1'),
  'auth-generation': (fx, _) => fx.store.db.update('auth_authority', {
    'auth_generation': 2,
  }, where: 'id=1'),
  'auth-owner': (fx, _) => fx.store.db.update('auth_authority', {
    'owner_id': 'B',
  }, where: 'id=1'),
  'auth-login': (fx, _) => fx.store.db.update('auth_authority', {
    'login_instance': 'A-2',
  }, where: 'id=1'),
  'auth-dropped': (fx, _) => fx.store.db.execute('DROP TABLE auth_authority'),
  'personal-other-live': (fx, _) => fx.store.db.insert('leases', {
    'name': 'personal_sync',
    'owner': 'other-engine',
    'until': _far,
  }, conflictAlgorithm: ConflictAlgorithm.replace),
  'personal-expired': (fx, _) => fx.store.db.update('leases', {
    'until': _past,
  }, where: "name='personal_sync'"),
  'personal-until-blob': (fx, _) => fx.store.db.rawUpdate(
    "UPDATE leases SET until=? WHERE name='personal_sync'",
    [Uint8List.fromList([0])],
  ),
  'native-identity': (fx, _) async => fx.native.process = 'process-2',
  'sharing-off': (fx, _) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('sharing_selected_v1', false);
  },
  'collector-stop': (fx, memory) async => memory.stop = true,
};

bool _isWrite(String sql) => RegExp(
  r'^\s*(INSERT|UPDATE|DELETE|REPLACE|CREATE|DROP)',
  caseSensitive: false,
).hasMatch(sql);

String _label(Object e) => switch (e) {
  V3Failure f => 'V3Failure:${f.code}',
  AuthFenceWait w => '${w.runtimeType}:${w.code}',
  SyncAdmissionDenied d => 'SyncAdmissionDenied:${d.reason.name}',
  StateError s => 'StateError:${s.message}',
  _ => e.runtimeType.toString(),
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final windowWrites = <String>[];

  Future<Map<String, Object?>> runCase({
    required List<String> names,
    required bool participating,
    required bool windowsOff,
    bool viaVerify = false,
    bool viaOldCurrent = false,
  }) async {
    FenceFacts.debugDisabled = windowsOff;
    SharedPreferences.setMockInitialValues({'sharing_selected_v1': true});
    FlutterSecureStorage.setMockInitialValues({});
    final fx = FenceFixture()
      ..factory = DatabaseStorage.decorateFactory(
        databaseFactoryFfi,
        // Public test API pinned by pubspec.lock; it only observes statements.
        // ignore: experimental_member_use
        (coordinated) => SqfliteDatabaseFactoryLogger(
          coordinated,
          options: SqfliteLoggerOptions(
            type: SqfliteDatabaseFactoryLoggerType.all,
            log: (e) {
              if (e is SqfliteLoggerSqlEvent &&
                  _isWrite(e.sql) &&
                  FenceFacts.debugInOpenWindow) {
                windowWrites.add(e.sql);
              }
            },
          ),
        ),
      );
    await fx.open();
    await fx.store.setMeta('local_dataset_id', 'local');
    await fx.store.setContext({
      'dataset_key': 'dataset',
      'consent_grant_id': 'grant',
      'connection_id': 'connection',
      'writer_epoch': 1,
      'contributor_fingerprint': sha256
          .convert(utf8.encode('sr-community-account|v1|A'))
          .toString()
          .substring(0, 32),
    });
    // This attempt's upload lease (what current()/verify() checks).
    await fx.store.db.insert('leases', {
      'name': 'upload',
      'owner': 'upload-run',
      'until': _far,
    });
    AuthCommitFenceBindings.businessUnits = _Units(fx.native);
    final sharing = SharingStatusService(
      serverCheck: () async => SharingServerDecision.allowed,
    );
    final memory = _Memory();
    var outcome = 'none';
    bool? live;
    Future<void> body(SyncSqlParticipation? permit) async {
      try {
        await NormalV3Writer.run(
          store: fx.store,
          sharing: sharing,
          owner: 'A',
          readSession: fx.readSession,
          participation: permit,
          body: (writer) async {
            for (final name in names) {
              await _mutations[name]!(fx, memory);
            }
            final Object? r;
            if (viaVerify) {
              // S2′ current(): read-only judgement + lease read.
              r = await writer.verifyRead((tx) async {
                final lease = await fx.store.leaseRow('upload', tx);
                return lease?['owner'] == 'upload-run';
              });
            } else if (viaOldCurrent) {
              // The pre-S2′ current(): a write fence around the lease renewal.
              r = await writer.atomic(
                (tx) => fx.store.renewLease(
                  'upload',
                  'upload-run',
                  const Duration(minutes: 5),
                  tx,
                ),
              );
            } else {
              r = await writer.atomic((tx) async {
                await fx.put(tx, 'written');
                return true;
              });
            }
            outcome = 'ok:$r';
          },
        );
      } catch (e) {
        outcome = _label(e);
      }
    }

    try {
      if (participating) {
        await SyncOperationAdmission.runPersonal(
          () async {
            final permit = SyncOperationAdmission.issueSqlParticipation()!;
            await SyncOperationAdmission.runDetached(() => body(permit));
            live = permit.isLive;
          },
          null,
          openStore: () async => fx.store,
          stopRequested: () => memory.stop,
        );
      } else {
        await body(null);
      }
    } catch (e) {
      outcome = 'collector:${_label(e)}';
    }
    final probe = [
      for (final r in await fx.store.db.query('probe'))
        '${r['k']}=${r['v']}',
    ];
    final result = <String, Object?>{
      'outcome': outcome,
      'probe': probe,
      'observations': fx.native.dbObservations.length,
      'begin': fx.native.begin,
      'end': fx.native.end,
      'live': live,
    };
    AuthCommitFenceBindings.businessUnits = null;
    fx.native.open = 0; // a refused permit is not left open by the port
    try {
      await fx.close();
    } finally {
      FenceFacts.debugDisabled = false;
    }
    return result;
  }

  test(
    'S1 windows decide exactly like direct reads over random fact states',
    () async {
      final names = _mutations.keys.toList();
      final outcomes = <String>{};
      for (final participating in [false, true]) {
        for (var seed = 0; seed < 70; seed++) {
          final random = Random(seed * 2 + (participating ? 1 : 0));
          final picked = <String>{
            for (var i = random.nextInt(3); i > 0; i--)
              names[random.nextInt(names.length)],
          }.toList();
          if (!participating) picked.remove('collector-stop');
          final off = await runCase(
            names: picked,
            participating: participating,
            windowsOff: true,
          );
          final on = await runCase(
            names: picked,
            participating: participating,
            windowsOff: false,
          );
          expect(
            on,
            off,
            reason: 'participating=$participating mutations=$picked',
          );
          outcomes.add(on['outcome'] as String);
        }
      }
      expect(windowWrites, isEmpty, reason: 'no write inside an open window');
      // The random states must reach the decisions they are meant to compare.
      expect(outcomes.length, greaterThanOrEqualTo(8), reason: '$outcomes');
    },
    timeout: const Timeout(Duration(minutes: 10)),
  );

  test(
    'S2′ verify() judges like the old write-fenced current() (independent: no admission)',
    () async {
      final names = _mutations.keys.toList();
      final outcomes = <String>{};
      for (final participating in [false, true]) {
        for (var seed = 0; seed < 70; seed++) {
          final random = Random(1000 + seed * 2 + (participating ? 1 : 0));
          final picked = <String>{
            for (var i = random.nextInt(3); i > 0; i--)
              names[random.nextInt(names.length)],
          }.toList();
          if (!participating) picked.remove('collector-stop');
          final old = await runCase(
            names: picked,
            participating: participating,
            windowsOff: true,
            viaOldCurrent: true,
          );
          final verify = await runCase(
            names: picked,
            participating: participating,
            windowsOff: false,
            viaVerify: true,
          );
          expect(
            {
              'outcome': verify['outcome'],
              'observations': verify['observations'],
              'live': verify['live'],
            },
            {
              'outcome': old['outcome'],
              'observations': old['observations'],
              'live': old['live'],
            },
            reason: 'participating=$participating mutations=$picked',
          );
          expect(verify['begin'], 0, reason: 'verify() takes no native permit');
          outcomes.add(verify['outcome'] as String);
        }
      }
      expect(windowWrites, isEmpty);
      expect(outcomes.length, greaterThanOrEqualTo(8), reason: '$outcomes');
    },
    timeout: const Timeout(Duration(minutes: 10)),
  );

  test(
    'a write after fence() renews the upload lease in its own transaction (S2′)',
    () async {
      for (final steal in [false, true]) {
        SharedPreferences.setMockInitialValues({'sharing_selected_v1': true});
        FlutterSecureStorage.setMockInitialValues({});
        final fx = FenceFixture();
        await fx.open();
        await fx.store.setMeta('local_dataset_id', 'local');
        await fx.store.setContext({
          'dataset_key': 'dataset',
          'consent_grant_id': 'grant',
          'connection_id': 'connection',
          'writer_epoch': 1,
          'contributor_fingerprint': sha256
              .convert(utf8.encode('sr-community-account|v1|A'))
              .toString()
              .substring(0, 32),
        });
        const soon = '2099-01-01T00:00:00.000Z';
        await fx.store.db.insert('leases', {
          'name': 'upload',
          'owner': 'upload-run',
          'until': soon,
        });
        AuthCommitFenceBindings.businessUnits = _Units(fx.native);
        Object? error;
        await NormalV3Writer.run(
          store: fx.store,
          sharing: SharingStatusService(
            serverCheck: () async => SharingServerDecision.allowed,
          ),
          owner: 'A',
          readSession: fx.readSession,
          body: (writer) async {
            // fence() passed; the lease is taken before the write starts.
            if (steal) {
              await fx.store.db.update('leases', {
                'owner': 'another-run',
              }, where: "name='upload'");
            }
            try {
              await NormalProductAuthority.renewingUploadLease(
                (tx) => fx.store.renewLease(
                  'upload',
                  'upload-run',
                  const Duration(minutes: 5),
                  tx,
                ),
                () => writer.atomic((tx) async {
                  await fx.put(tx, 'fenced');
                  return true;
                }),
              );
            } catch (e) {
              error = e;
            }
          },
        );
        final probe = await fx.store.db.query('probe');
        final lease = (await fx.store.leaseRow('upload'))!;
        if (steal) {
          expect(error, isA<V3Failure>());
          expect((error as V3Failure).code, 'context_mismatch');
          expect((error as V3Failure).retryable, isFalse);
          expect(probe, isEmpty, reason: 'the write is refused with the lease');
        } else {
          expect(error, isNull);
          expect(probe, hasLength(1));
          expect(
            lease['until'],
            isNot(soon),
            reason: 'renewed in the same transaction',
          );
        }
        AuthCommitFenceBindings.businessUnits = null;
        await fx.close();
      }
    },
  );

  test('lease until keeps the SQLite comparison for non-text values', () {
    expect(FenceFacts.sqliteGreaterThanText('2099', '2026'), isTrue);
    expect(FenceFacts.sqliteGreaterThanText('2000', '2026'), isFalse);
    expect(FenceFacts.sqliteGreaterThanText('2026', '2026'), isFalse);
    expect(
      FenceFacts.sqliteGreaterThanText(Uint8List.fromList([0]), '2026'),
      isTrue,
    );
    expect(FenceFacts.sqliteGreaterThanText(2099, '2026'), isFalse);
    expect(FenceFacts.sqliteGreaterThanText(null, '2026'), isFalse);
  });

  test('a closed window is never read, a failed read is not remembered, rows are frozen', () async {
    sqfliteFfiInit();
    final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    await db.execute('CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)');
    await db.insert('meta', {'key': 'k', 'value': 'v1'});
    late Future<List<Map<String, Object?>>> Function() later;
    var reads = 0;
    Future<List<Map<String, Object?>>> read() {
      reads++;
      return db.rawQuery('SELECT value FROM meta WHERE key=?', ['k']);
    }

    await FenceFacts.window(db, () async {
      expect((await FenceFacts.rows(db, 'meta:k', read)).single['value'], 'v1');
      expect((await FenceFacts.rows(db, 'meta:k', read)).single['value'], 'v1');
      expect(reads, 1);
      final rows = await FenceFacts.rows(db, 'meta:k', read);
      expect(() => (rows.single as Map)['value'] = 'x', throwsUnsupportedError);
      later = () => FenceFacts.rows(db, 'meta:k', read);
      // inner window: its own memory
      await FenceFacts.window(db, () async {
        await FenceFacts.rows(db, 'meta:k', read);
      });
      expect(reads, 2);
      var failures = 0;
      Future<List<Map<String, Object?>>> failing() async {
        failures++;
        throw StateError('boom');
      }

      await expectLater(FenceFacts.rows(db, 'fail', failing), throwsStateError);
      await expectLater(FenceFacts.rows(db, 'fail', failing), throwsStateError);
      expect(failures, 2);
    });
    await db.update('meta', {'value': 'v2'}, where: "key='k'");
    expect((await later()).single['value'], 'v2', reason: 'closed window');
    await db.close();
  });
}
