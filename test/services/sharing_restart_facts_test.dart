// D274 R2: Dart-side facts from their sources (design v4.5 B′, §8 정본 한 줄).
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/sharing_restart_state.dart';
import 'package:safetyreport/services/sharing_restart_facts.dart';
import 'package:safetyreport/services/sharing_restart_request.dart';
import 'package:safetyreport/services/transfer_intake.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const d = '0f8fad5b-d9cb-469f-a165-70867728950e';

Map<String, Object?> stable() => {
  'id': 1,
  'format_version': 1,
  'db_incarnation': d,
  'auth_generation': 3,
  'phase': 'stable',
  'owner_id': 'o',
  'login_instance': 'l',
  'pending_op_id': null,
  'transition_kind': null,
  'target_descriptor': null,
  'last_completed_op_id': null,
  'last_completed_descriptor': null,
  'last_completed_generation': null,
  'last_completed_phase': null,
};

void main() {
  test(
    'deletion pending meta rows: absent / present / malformed is unreadable',
    () {
      expect(deletionPendingFromMeta(const []), TransferRead.absent);
      expect(
        deletionPendingFromMeta([
          {'key': 'deletion_pending:a', 'value': '{"state":"prepared"}'},
        ]),
        TransferRead.present,
      );
      for (final bad in [
        {'key': 'deletion_pending:a', 'value': ''},
        {'key': 'deletion_pending:a', 'value': 1},
        {'key': 'deletion_pending:a', 'value': null},
        {'key': 'other', 'value': 'x'},
      ]) {
        expect(deletionPendingFromMeta([bad]), TransferRead.unreadable);
      }
    },
  );

  test(
    'community rows → authority, official scope pending, deletion pending',
    () {
      final absent = communityFactsFromRows(
        const TransferCommunityRows.absent(),
      );
      expect(absent.authorityDbUuid.state, TransferRead.absent);
      expect(absent.deletionPending, TransferRead.absent);
      final unreadable = communityFactsFromRows(
        const TransferCommunityRows.unreadable(),
      );
      expect(unreadable.authorityDbUuid.state, TransferRead.unreadable);
      expect(unreadable.officialScopePending, TransferRead.unreadable);
      expect(unreadable.deletionPending, TransferRead.unreadable);

      final ok = communityFactsFromRows(
        TransferCommunityRows.present(
          authorityTable: true,
          authority: [stable()],
          deletionPending: const [],
        ),
      );
      expect(ok.authorityDbUuid.value, d);
      expect(ok.officialScopePending, TransferRead.absent);

      final official = communityFactsFromRows(
        TransferCommunityRows.present(
          authorityTable: true,
          authority: [
            {
              ...stable(),
              'phase': 'transitioning',
              'pending_op_id': 'op',
              'transition_kind': 'officialScope',
              'target_descriptor': '{}',
            },
          ],
          deletionPending: const [],
        ),
      );
      expect(official.officialScopePending, TransferRead.present);

      final noTable = communityFactsFromRows(
        const TransferCommunityRows.present(
          authorityTable: false,
          authority: [],
          deletionPending: [],
        ),
      );
      expect(noTable.authorityDbUuid.state, TransferRead.absent);

      // A malformed row is unknown, never absent.
      final bad = communityFactsFromRows(
        TransferCommunityRows.present(
          authorityTable: true,
          authority: [
            {...stable(), 'auth_generation': '3'},
          ],
          deletionPending: const [],
        ),
      );
      expect(bad.authorityDbUuid.state, TransferRead.unreadable);
      expect(bad.officialScopePending, TransferRead.unreadable);
    },
  );

  test(
    'one interpreter: envelope rows read the same as sqflite rows of the same DB',
    () async {
      sqfliteFfiInit();
      final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
      addTearDown(db.close);
      await db.execute(AuthCommitFence.schema);
      await db.insert('auth_authority', stable());
      final direct = await db.query('auth_authority', where: 'id=1');
      Map<String, Object?> envelope(Object? v) => switch (v) {
        null => {'t': 'null', 'v': null},
        int() => {'t': 'int', 'v': v},
        String() => {'t': 'text', 'v': v},
        _ => throw StateError('type'),
      };
      final evidence = TransferEvidence.fromWire(
        _wire({
          'state': 'present',
          'authorityTable': true,
          'authority': [
            {for (final e in direct.single.entries) e.key: envelope(e.value)},
          ],
          'deletionPending': [
            {
              'key': 'deletion_pending:x',
              'value': {'t': 'text', 'v': '{"state":"prepared"}'},
            },
          ],
          'creationReceipt': const [],
        }),
        expectedSharedFiles: const ['databases/community.db'],
        sharedPrefsKeys: TransferRead.absent,
      )!;
      final viaEnvelope = AuthCommitFence.authorityFromRows(
        tablePresent: true,
        rows: evidence.communityRows.authority!,
      )!;
      final viaDb = AuthCommitFence.authorityFromRows(
        tablePresent: true,
        rows: direct,
      )!;
      expect(viaEnvelope.row, viaDb.row);
      for (final k in viaDb.row.keys) {
        expect(
          viaEnvelope.row[k].runtimeType,
          viaDb.row[k].runtimeType,
          reason: k,
        );
      }
      expect(
        deletionPendingFromMeta(evidence.communityRows.deletionPending!),
        TransferRead.present,
      );
    },
  );

  test(
    'envelope types: real → double, blob → bytes; malformed envelope rejects all',
    () {
      Object? one(Map<String, Object?> env) => TransferEvidence.fromWire(
        _wire({
          'state': 'present',
          'authorityTable': true,
          'authority': [
            {'c': env},
          ],
          'deletionPending': const [],
          'creationReceipt': const [],
        }),
        expectedSharedFiles: const ['databases/community.db'],
        sharedPrefsKeys: TransferRead.absent,
      )?.communityRows.authority!.single['c'];
      expect(one({'t': 'real', 'v': 1}), isA<double>());
      expect(one({'t': 'blob', 'v': 'AQI='}), Uint8List.fromList([1, 2]));
      for (final bad in [
        {'t': 'int', 'v': '1'},
        {'t': 'text', 'v': 1},
        {'t': 'null', 'v': 0},
        {'t': 'blob', 'v': '%%'},
        {'t': 'date', 'v': 'x'},
        {'t': 'int'},
      ]) {
        expect(
          TransferEvidence.fromWire(
            _wire({
              'state': 'present',
              'authorityTable': true,
              'authority': [
                {'c': bad},
              ],
              'deletionPending': const [],
              'creationReceipt': const [],
            }),
            expectedSharedFiles: const ['databases/community.db'],
            sharedPrefsKeys: TransferRead.absent,
          ),
          isNull,
          reason: '$bad',
        );
      }
    },
  );

  test('rows are absent exactly when there is no community.db (v4.5a)', () {
    TransferEvidence? parse(Map<String, Object?> rows, String reason) =>
        TransferEvidence.fromWire(
          _wire(
            rows,
            incarnation: {'state': 'absent', 'value': null, 'reason': reason},
          ),
          expectedSharedFiles: const ['databases/community.db'],
          sharedPrefsKeys: TransferRead.absent,
        );
    const absentRows = {
      'state': 'absent',
      'authorityTable': null,
      'authority': null,
      'deletionPending': null,
      'creationReceipt': null,
    };
    const presentRows = {
      'state': 'present',
      'authorityTable': false,
      'authority': <Object?>[],
      'deletionPending': <Object?>[],
      'creationReceipt': <Object?>[],
    };
    expect(parse(absentRows, 'noSharedDb'), isNotNull);
    // A DB without a db_incarnation row: incarnation absent/read, rows present (authority facts kept).
    expect(parse(presentRows, 'read'), isNotNull);
    expect(parse(absentRows, 'read'), isNull);
    expect(parse(presentRows, 'noSharedDb'), isNull);
  });

  test('a complete user restart quarantine is own history and never starts T2', () {
    TransferEvidence ev(TransferQuarantineState restart) => TransferEvidence(
      sharedFiles: const {'databases/community.db': TransferRead.absent},
      sharedPrefsKeys: TransferRead.present,
      nativeControlFamily: TransferRead.absent,
      ownerCreationRecord: TransferRead.absent,
      attestationSequence: TransferRead.absent,
      nativeWorkState: TransferRead.absent,
      ledger: TransferLedger.neverBound,
      cRowMismatch: TransferRead.absent,
      personalAccountChange: TransferRead.absent,
      quarantine: TransferQuarantineState.complete,
      quarantineId: 'r',
      userRestart: restart,
      userRestartId: restart == TransferQuarantineState.none ? null : 'r',
    );
    final complete = decideTransfer(ev(TransferQuarantineState.complete));
    expect(complete, isA<NotTransferred>());
    expect((complete as NotTransferred).reason, 'no shared files');
    // Issue 151: even without userRestart complete, decideTransfer never returns TransferredIn.
    final none = decideTransfer(ev(TransferQuarantineState.none));
    expect(none, isA<NotTransferred>());
    expect((none as NotTransferred).reason, 'transfer intake disabled');
  });

  group('request record (I0-1)', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('restart_req'));
    tearDown(() => dir.deleteSync(recursive: true));

    const id = '9b2f7a3e-1c4d-4e8f-a1b2-c3d4e5f60718';

    test('absent, round trip of every state, and strict key set', () async {
      final store = SharingRestartRequestStore(noBackupRoot: dir.path);
      expect(await store.read(), isA<RestartRequestAbsent>());
      final r = SharingRestartRecord.requested(
        restartId: id,
        eligibility: SharingRestartVerdict.sourceMismatchDuringRecovery,
        sourceReason: SharingRestartSourceReason.boundIncarnationMismatch,
        requestedAtSec: 100,
      );
      // The R1 blank decision reasons are request outcomes too (I0-1 outcome = every I0-3 reason wire).
      for (final reason in const [
        'recovery_pending',
        'archive_orphan',
        'control_family_lost',
        'quarantine_manifest_invalid',
      ]) {
        final w = r.notApplied(reason).toWire();
        expect(SharingRestartRecord.fromWire(w).outcome, reason);
      }
      for (final rec in [
        r,
        r.failedStart(),
        r.applied(),
        r.notApplied('now_healthy'),
      ]) {
        final w = rec.toWire();
        expect(w.keys.toSet().length, 9);
        final back = SharingRestartRecord.fromWire(w);
        expect(back.toWire(), w);
      }
    });

    test('malformed or unreadable is never absent', () async {
      final f = File('${dir.path}/sharing-restart/request.json')
        ..createSync(recursive: true)
        ..writeAsStringSync('{"formatVersion":1}');
      final store = SharingRestartRequestStore(noBackupRoot: dir.path);
      expect(
        (await store.read() as RestartRequestUnreadable).reason,
        'request_malformed',
      );
      f.writeAsStringSync('not json');
      expect(await store.read(), isA<RestartRequestUnreadable>());
    });

    test(
      'invariants: sourceReason only with the source verdict; state fields',
      () {
        final base = SharingRestartRecord.requested(
          restartId: id,
          eligibility: SharingRestartVerdict.unboundDamage,
          requestedAtSec: 1,
        ).toWire();
        for (final mutate in <void Function(Map<String, Object?>)>[
          (w) => w['sourceReason'] = 'source_uuid_absent',
          (w) => w['outcome'] = 'applied',
          (w) => w['quarantineId'] = id,
          (w) => w['state'] = 'applied',
          (w) => w['state'] = 'not_applied',
          (w) => w['restartId'] = 'x',
          (w) => w['eligibility'] = 'healthy',
          (w) => w['extra'] = 1,
          (w) => w.remove('outcome'),
          (w) => w['formatVersion'] = 2,
          (w) => w['formatVersion'] = 1.0,
          (w) => w['requestedAtSec'] = 1.0,
          (w) => w['failedStarts'] = 0.0,
          (w) => w['failedStarts'] = -1,
          (w) => w['failedStarts'] = '1',
          (w) => w.remove('failedStarts'),
        ]) {
          final w = Map<String, Object?>.from(base);
          mutate(w);
          expect(
            () => SharingRestartRecord.fromWire(w),
            throwsFormatException,
            reason: '$w',
          );
        }
        expect(
          () => SharingRestartRecord.requested(
            restartId: id,
            eligibility: SharingRestartVerdict.sourceMismatchDuringRecovery,
            requestedAtSec: 1,
          ),
          throwsFormatException,
        );
      },
    );
  });
}

Map<String, Object?> _wire(
  Map<String, Object?> rows, {
  Map<String, Object?> incarnation = const {
    'state': 'present',
    'value': d,
    'reason': 'read',
  },
}) => {
  'version': 3,
  'sharedFiles': {
    'databases/community.db': {'state': 'present', 'bytes': 1},
  },
  'decisive': {
    'nativeControlFamily': 'present',
    'ownerCreationRecord': 'present',
    'attestationSequence': 'present',
    'nativeWorkState': 'present',
  },
  'ledger': 'bound',
  'creationReceipt': rows['state'] == 'absent'
      ? {'state': 'absent', 'rows': null}
      : {'state': 'present', 'rows': <Object?>[]},
  'quarantine': {'state': 'none', 'id': null, 'phase': null},
  'sharedDbIncarnation': incarnation,
  'userRestart': {'state': 'none', 'id': null},
  'communityRows': rows,
};
