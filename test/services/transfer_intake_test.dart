// optlink-4.9.1 CREATION-SCOPE §6 F6 T2 (D245/D247/D248): pure decision + strict wire parser.
// Inputs mirror creation-scope-fixtures CS25–CS30. The physical readers are covered by the
// adapter tests; here every input is typed evidence, and every read failure must stay non-T.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/transfer_intake.dart';
import 'package:safetyreport/services/transfer_owner_facts.dart';

const files = [
  'databases/community.db',
  'databases/community.db-wal',
  'shared_prefs/community_native_work.xml',
];

TransferEvidence ev({
  Map<String, TransferRead>? sharedFiles,
  TransferRead sharedPrefsKeys = TransferRead.absent,
  TransferRead control = TransferRead.absent,
  TransferRead record = TransferRead.absent,
  TransferRead sequence = TransferRead.absent,
  TransferRead work = TransferRead.absent,
  TransferLedger ledger = TransferLedger.neverBound,
  TransferRead cRow = TransferRead.absent,
  TransferRead personal = TransferRead.absent,
  TransferQuarantineState quarantine = TransferQuarantineState.none,
  String? quarantineId,
}) => TransferEvidence(
  sharedFiles: sharedFiles ?? {for (final f in files) f: TransferRead.absent},
  sharedPrefsKeys: sharedPrefsKeys,
  nativeControlFamily: control,
  ownerCreationRecord: record,
  attestationSequence: sequence,
  nativeWorkState: work,
  ledger: ledger,
  cRowMismatch: cRow,
  personalAccountChange: personal,
  quarantine: quarantine,
  quarantineId: quarantineId,
);

Map<String, TransferRead> copied([TransferRead state = TransferRead.present]) =>
    {for (final f in files) f: state};

void expectT(TransferDecision d, TransferRoute route, TransferContent content) {
  expect(d, isA<TransferredIn>());
  final t = d as TransferredIn;
  expect(t.route, route);
  expect(t.content, content);
}

void main() {
  test(
    'F6 preflight for the 197 disk layout after WorkManager pruning',
    () async {
      // TransferDecisiveEvidenceTest reads the matching layout with the actual native readers.
      final fixture = File('test/fixtures/transfer_evidence_v3.json');
      final wire =
          jsonDecode(fixture.readAsStringSync()) as Map<String, dynamic>;
      Future<TransferDecision> preflight() async {
        final evidence = TransferEvidence.fromWire(
          wire,
          expectedSharedFiles: const ['databases/community.db'],
          sharedPrefsKeys: TransferRead.present,
        )!;
        final c = await cRowMismatchFrom(
          evidence.creationReceipt,
          installation: () =>
              throw StateError('No receipt needs installation lookup'),
          creationRecord: () =>
              throw StateError('No receipt needs record lookup'),
        );
        expect(c, TransferRead.absent);
        expect(evidence.ledger, TransferLedger.neverBound);
        return decideTransfer(
          evidence.withOwnerFacts(
            cRowMismatch: c,
            personalAccountChange: TransferRead.absent,
          ),
        );
      }

      expectT(
        await preflight(),
        TransferRoute.decisiveAbsent,
        TransferContent.sharedFiles,
      );
      (wire['decisive'] as Map)['nativeWorkState'] = 'present';
      expect(await preflight(), isA<NotTransferred>());
    },
  );

  group('T2 decision', () {
    test(
      'CS25 old-source D2D: shared files copied, decisive set all Absent → T (a), files',
      () {
        expectT(
          decideTransfer(ev(sharedFiles: copied())),
          TransferRoute.decisiveAbsent,
          TransferContent.sharedFiles,
        );
      },
    );

    test(
      'CS25 D247 variant: only the transferable native work prefs were copied → still T',
      () {
        final only = {for (final f in files) f: TransferRead.absent}
          ..['shared_prefs/community_native_work.xml'] = TransferRead.present;
        expectT(
          decideTransfer(ev(sharedFiles: only)),
          TransferRoute.decisiveAbsent,
          TransferContent.sharedFiles,
        );
      },
    );

    test(
      'CS26 new-source D2D: files excluded by T1 but shared prefs keys came along → T, keys only (D248)',
      () {
        expectT(
          decideTransfer(ev(sharedPrefsKeys: TransferRead.present)),
          TransferRoute.decisiveAbsent,
          TransferContent.sharedPrefsKeysOnly,
        );
      },
    );

    test('no shared content at all → not transferred (plain new install)', () {
      expect(decideTransfer(ev()), isA<NotTransferred>());
    });

    test(
      'shared prefs keys alone never count while any decisive store is present (same phone)',
      () {
        for (final d in [
          ev(
            sharedPrefsKeys: TransferRead.present,
            control: TransferRead.present,
          ),
          ev(
            sharedPrefsKeys: TransferRead.present,
            record: TransferRead.present,
          ),
          ev(
            sharedPrefsKeys: TransferRead.present,
            sequence: TransferRead.present,
          ),
          ev(sharedPrefsKeys: TransferRead.present, work: TransferRead.present),
        ]) {
          expect(decideTransfer(d), isA<NotTransferred>());
        }
      },
    );

    test(
      'CS27 C row with a bound ledger or a pending operation → existing rows, not T',
      () {
        for (final ledger in [TransferLedger.bound, TransferLedger.pending]) {
          final d = decideTransfer(
            ev(
              sharedFiles: copied(),
              control: TransferRead.present,
              cRow: TransferRead.present,
              ledger: ledger,
            ),
          );
          expect(d, isA<NotTransferred>(), reason: '$ledger');
        }
      },
    );

    test(
      'T2(b): C row proven with a never-bound ledger → T even though the control family exists',
      () {
        expectT(
          decideTransfer(
            ev(
              sharedFiles: copied(),
              control: TransferRead.present,
              cRow: TransferRead.present,
            ),
          ),
          TransferRoute.cRowNeverBound,
          TransferContent.sharedFiles,
        );
      },
    );

    test(
      'T2(b) needs copied shared files: a C row cannot be proven from prefs keys alone',
      () {
        final d = decideTransfer(
          ev(
            sharedPrefsKeys: TransferRead.present,
            control: TransferRead.present,
            cRow: TransferRead.present,
          ),
        );
        expect(d, isA<NotTransferred>());
      },
    );

    test(
      'CS28 each decisive read failure (none present) → unresolved, never T and never Absent',
      () {
        final cases = {
          'control': ev(
            sharedFiles: copied(),
            control: TransferRead.unreadable,
          ),
          'record': ev(sharedFiles: copied(), record: TransferRead.unreadable),
          'sequence': ev(
            sharedFiles: copied(),
            sequence: TransferRead.unreadable,
          ),
          'work': ev(sharedFiles: copied(), work: TransferRead.unreadable),
          'keys-only control': ev(
            sharedPrefsKeys: TransferRead.present,
            control: TransferRead.unreadable,
          ),
        };
        cases.forEach(
          (name, e) => expect(
            decideTransfer(e),
            isA<TransferUnresolved>(),
            reason: name,
          ),
        );
      },
    );

    test(
      'CS28 a shared file read failure → unresolved even when the decisive set is Absent',
      () {
        for (final f in files) {
          final m = copied(TransferRead.absent)..[f] = TransferRead.unreadable;
          expect(
            decideTransfer(ev(sharedFiles: m)),
            isA<TransferUnresolved>(),
            reason: f,
          );
          final mixed = copied()..[f] = TransferRead.unreadable;
          expect(
            decideTransfer(ev(sharedFiles: mixed)),
            isA<TransferUnresolved>(),
            reason: '$f mixed',
          );
        }
      },
    );

    test(
      'CS28 shared prefs keys unreadable while the decisive set is Absent → unresolved',
      () {
        expect(
          decideTransfer(ev(sharedPrefsKeys: TransferRead.unreadable)),
          isA<TransferUnresolved>(),
        );
        expect(
          decideTransfer(
            ev(sharedFiles: copied(), sharedPrefsKeys: TransferRead.unreadable),
          ),
          isA<TransferUnresolved>(),
        );
      },
    );

    test(
      'T2(b) undecidable (C row or ledger unreadable) with a present decisive store → unresolved',
      () {
        expect(
          decideTransfer(
            ev(
              sharedFiles: copied(),
              control: TransferRead.present,
              cRow: TransferRead.unreadable,
            ),
          ),
          isA<TransferUnresolved>(),
        );
        expect(
          decideTransfer(
            ev(
              sharedFiles: copied(),
              control: TransferRead.present,
              cRow: TransferRead.present,
              ledger: TransferLedger.unreadable,
            ),
          ),
          isA<TransferUnresolved>(),
        );
      },
    );

    test(
      'T2(a) already proven: an unreadable C row/ledger does not matter',
      () {
        expectT(
          decideTransfer(
            ev(
              sharedFiles: copied(),
              cRow: TransferRead.unreadable,
              ledger: TransferLedger.unreadable,
            ),
          ),
          TransferRoute.decisiveAbsent,
          TransferContent.sharedFiles,
        );
      },
    );

    test(
      'CS29 an unfinished quarantine resumes as the same quarantine, whatever the reads say now',
      () {
        final d = decideTransfer(
          ev(
            quarantine: TransferQuarantineState.inProgress,
            quarantineId: 'q-1',
            control: TransferRead.unreadable,
            sharedFiles: copied(TransferRead.unreadable),
          ),
        );
        expect(d, isA<TransferResume>());
        expect((d as TransferResume).quarantineId, 'q-1');
      },
    );

    test(
      'a completed quarantine is history, not a reason to quarantine again',
      () {
        expect(
          decideTransfer(
            ev(
              quarantine: TransferQuarantineState.complete,
              quarantineId: 'q-1',
            ),
          ),
          isA<NotTransferred>(),
        );
      },
    );

    test(
      'CS30 same-phone D244 upgrade: control row in noBackup, no C row → not T (D244 path)',
      () {
        expect(
          decideTransfer(
            ev(
              sharedFiles: copied(),
              sharedPrefsKeys: TransferRead.present,
              control: TransferRead.present,
            ),
          ),
          isA<NotTransferred>(),
        );
      },
    );

    test('an empty (0B) control file is PRESENT, so it is never T(a)', () {
      // The native reader reports the 0B/literal empty control file as present (D228 input).
      expect(
        decideTransfer(
          ev(sharedFiles: copied(), control: TransferRead.present),
        ),
        isA<NotTransferred>(),
      );
    });

    test(
      'T4 personal account-change rows are handed on, never decided away',
      () {
        for (final p in TransferRead.values) {
          final d = decideTransfer(ev(sharedFiles: copied(), personal: p));
          expect((d as TransferredIn).personalAccountChange, p);
        }
      },
    );
  });

  group('transferEvidence wire v3 (strict)', () {
    Map<String, Object?> wire() => {
      'version': 3,
      'sharedFiles': <String, Object?>{
        for (final f in files)
          f: <String, Object?>{'state': 'present', 'bytes': 4096},
      },
      'decisive': <String, Object?>{
        'nativeControlFamily': 'absent',
        'ownerCreationRecord': 'absent',
        'attestationSequence': 'absent',
        'nativeWorkState': 'absent',
      },
      'ledger': 'neverBound',
      'creationReceipt': {'state': 'present', 'rows': <Object>[]},
      'quarantine': {'state': 'none', 'id': null, 'phase': null},
      'sharedDbIncarnation': {
        'state': 'present',
        'value': '0f8fad5b-d9cb-469f-a165-70867728950e',
        'reason': 'read',
      },
      'userRestart': {'state': 'none', 'id': null},
      'communityRows': {
        'state': 'present',
        'authorityTable': false,
        'authority': <Object?>[],
        'deletionPending': <Object?>[],
        'creationReceipt': <Object?>[],
      },
    };

    TransferEvidence? parse(Object? w) => TransferEvidence.fromWire(
      w,
      expectedSharedFiles: files,
      sharedPrefsKeys: TransferRead.absent,

    );

    test('a complete reply parses into the same decision as CS25', () {
      final e = parse(wire())!;
      expect(e.sharedFiles.values.toSet(), {TransferRead.present});
      expect(e.creationReceipt.rows, isEmpty);
      expectT(
        decideTransfer(e),
        TransferRoute.decisiveAbsent,
        TransferContent.sharedFiles,
      );
    });

    test('an absent file carries null bytes; present needs a byte count', () {
      final w = wire();
      (w['sharedFiles'] as Map)[files.first] = {
        'state': 'absent',
        'bytes': null,
      };
      expect(parse(w)!.sharedFiles[files.first], TransferRead.absent);
      final bad = wire();
      (bad['sharedFiles'] as Map)[files.first] = {
        'state': 'present',
        'bytes': null,
      };
      expect(parse(bad), isNull);
    });

    test(
      'the copied DB incarnation is carried strictly (D246 manifest lineage)',
      () {
        final e = parse(wire())!;
        expect(e.sharedDbIncarnation.state, TransferRead.present);
        expect(
          e.sharedDbIncarnation.value,
          '0f8fad5b-d9cb-469f-a165-70867728950e',
        );
        final none = parse(
          wire()
            ..['sharedDbIncarnation'] = {
              'state': 'absent',
              'value': null,
              'reason': 'noSharedDb',
            }
            // v2: no community.db is the one fact both replies share (design v4.5a).
            ..['communityRows'] = {
              'state': 'absent',
              'authorityTable': null,
              'authority': null,
              'deletionPending': null,
              'creationReceipt': null,
            },
        )!;
        expect(none.sharedDbIncarnation.reason, 'noSharedDb');
        final failed = parse(
          wire()
            ..['sharedDbIncarnation'] = {
              'state': 'unreadable',
              'value': null,
              'reason': 'read',
            },
        )!;
        expect(failed.sharedDbIncarnation.state, TransferRead.unreadable);
        for (final bad in [
          {'state': 'present', 'value': null, 'reason': 'read'},
          {'state': 'present', 'value': '', 'reason': 'read'},
          {'state': 'present', 'value': 'not-a-uuid', 'reason': 'read'},
          {
            'state': 'absent',
            'value': '0f8fad5b-d9cb-469f-a165-70867728950e',
            'reason': 'read',
          },
          {'state': 'unreadable', 'value': null, 'reason': 'noSharedDb'},
          {
            'state': 'present',
            'value': '0f8fad5b-d9cb-469f-a165-70867728950e',
            'reason': 'guess',
          },
        ]) {
          expect(
            parse(wire()..['sharedDbIncarnation'] = bad),
            isNull,
            reason: '$bad',
          );
        }
        expect(parse(wire()..remove('sharedDbIncarnation')), isNull);
      },
    );

    test('in-progress quarantine names its phase; other states carry none', () {
      expect(
        parse(
          wire()
            ..['quarantine'] = {
              'state': 'inProgress',
              'id': 'q-7',
              'phase': 'keysRecorded',
            },
        )!.quarantinePhase,
        'keysRecorded',
      );
      for (final bad in [
        {'state': 'inProgress', 'id': 'q-7', 'phase': null},
        {'state': 'inProgress', 'id': 'q-7', 'phase': 'complete'},
        {'state': 'complete', 'id': 'q-7', 'phase': 'moving'},
        {'state': 'none', 'id': null, 'phase': 'moving'},
        {'state': 'none', 'id': null},
      ]) {
        expect(parse(wire()..['quarantine'] = bad), isNull, reason: '$bad');
      }
    });

    test('in-progress quarantine needs its id', () {
      final w = wire()
        ..['quarantine'] = {
          'state': 'inProgress',
          'id': 'q-7',
          'phase': 'moving',
        };
      expect(parse(w)!.quarantineId, 'q-7');
      expect(
        parse(
          wire()
            ..['quarantine'] = {
              'state': 'inProgress',
              'id': null,
              'phase': 'moving',
            },
        ),
        isNull,
      );
    });

    test(
      'anything malformed is rejected as a whole (caller treats it as unreadable)',
      () {
        final mutations = <String, void Function(Map<String, Object?>)>{
          'version 1': (w) => w['version'] = 1,
          'version 2': (w) => w['version'] = 2,
          'version real': (w) => w['version'] = 3.0,
          'missing receipt': (w) => w.remove('creationReceipt'),
          'missing rows': (w) => w['creationReceipt'] = {'state': 'absent'},
          'nonempty absent': (w) =>
              w['creationReceipt'] = {'state': 'absent', 'rows': []},
          'bad SQLite envelope': (w) => w['creationReceipt'] = {
            'state': 'present',
            'rows': [
              {'t': 'int', 'v': '17'},
            ],
          },
          'extra top key': (w) => w['extra'] = 1,
          'missing ledger': (w) => w.remove('ledger'),
          'unknown ledger': (w) => w['ledger'] = 'maybe',
          'unknown decisive value': (w) =>
              (w['decisive'] as Map)['nativeWorkState'] = 'empty',
          'missing decisive key': (w) =>
              (w['decisive'] as Map).remove('ownerCreationRecord'),
          'extra decisive key': (w) =>
              (w['decisive'] as Map)['installId'] = 'absent',
          'missing shared file': (w) =>
              (w['sharedFiles'] as Map).remove(files.last),
          'extra shared file': (w) => (w['sharedFiles'] as Map)['files/other'] =
              {'state': 'absent', 'bytes': null},
          'file extra field': (w) =>
              ((w['sharedFiles'] as Map)[files.first] as Map)['sha'] = 'x',
          'negative bytes': (w) =>
              ((w['sharedFiles'] as Map)[files.first] as Map)['bytes'] = -1,
          'unknown quarantine': (w) =>
              w['quarantine'] = {'state': 'partial', 'id': null, 'phase': null},
          'quarantine id without one': (w) =>
              w['quarantine'] = {'state': 'none', 'id': 'q', 'phase': null},
          'native cRowMismatch key (v2 removed it)': (w) =>
              w['cRowMismatch'] = 'absent',
          'native personalAccountChange key (v2 removed it)': (w) =>
              w['personalAccountChange'] = 'absent',
        };
        mutations.forEach((name, mutate) {
          final w = wire();
          mutate(w);
          expect(parse(w), isNull, reason: name);
        });
        expect(parse(null), isNull);
        expect(parse('x'), isNull);
      },
    );
  });
}
