import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';

void main() {
  final lines = <String>[];
  setUp(() {
    lines.clear();
    RuntimeDiagnostics.enabled = true;
    RuntimeDiagnostics.sink = lines.add;
    RuntimeDiagnostics.resetUploadStallsForTest();
    RuntimeDiagnostics.resetParticipationForTest();
  });
  tearDown(() {
    RuntimeDiagnostics.enabled = true;
    RuntimeDiagnostics.sink = null;
  });
  Map<String, Object?> record(String line) =>
      (jsonDecode(line.substring('SR_U2 '.length)) as Map)
          .cast<String, Object?>();

  test('a busy admission line carries the refusing source and holder', () {
    RuntimeDiagnostics.uploadStall(
      UploadStallPhase.v3Admission,
      code: 'normal_admission_busy',
      refusal: AdmissionRefusalSource.personalSyncLease,
      holderEntry: AdmissionWorkEntry.unknown,
      holderShortSql: true,
      holderDead: false,
    );

    final row = record(lines.single);
    expect(row['event'], 'uploadStall');
    expect(row['code'], 'normal_admission_busy');
    expect(row['refusal'], 'personalSyncLease');
    expect(row['holder_entry'], 'unknown');
    expect(row['holder_short_sql'], isTrue);
    expect(row['holder_dead'], isFalse);
  });

  test('in-tx S4 lease contention uses distinct personalSyncLeaseInTx refusal', () {
    RuntimeDiagnostics.uploadStall(
      UploadStallPhase.v3Admission,
      code: 'normal_admission_busy',
      refusal: AdmissionRefusalSource.personalSyncLeaseInTx,
      holderEntry: AdmissionWorkEntry.unknown,
      holderShortSql: false,
      holderDead: false,
    );

    final row = record(lines.single);
    expect(row['event'], 'uploadStall');
    expect(row['code'], 'normal_admission_busy');
    expect(row['refusal'], 'personalSyncLeaseInTx');
    expect(row['holder_dead'], isFalse);
  });

  test('an owner-change refusal uses the closed admission event', () {
    RuntimeDiagnostics.admission(
      AdmissionRefusalSource.activeOwner,
      holderEntry: AdmissionWorkEntry.accountChange,
      holderShortSql: false,
    );

    final row = record(lines.single);
    expect(row['event'], 'admission');
    expect(row['code'], 'normal_admission_busy');
    expect(row['refusal'], 'activeOwner');
    expect(row['holder_entry'], 'accountChange');
    expect(row['holder_short_sql'], isFalse);
    expect(row.containsKey('holder_dead'), isFalse);
  });

  test('permit events record each stage once with a short sequence', () {
    RuntimeDiagnostics.participation(
      ParticipationStage.issued,
      permit: 7,
      granted: true,
    );
    RuntimeDiagnostics.participation(
      ParticipationStage.issued,
      permit: 7,
      granted: true,
    );
    RuntimeDiagnostics.participation(ParticipationStage.handed, permit: 7);
    RuntimeDiagnostics.participation(ParticipationStage.consumed, permit: 7);
    RuntimeDiagnostics.participation(
      ParticipationStage.ended,
      permit: 8,
      reason: ParticipationEndReason.ownerEnded,
    );
    RuntimeDiagnostics.participation(
      ParticipationStage.issued,
      granted: false,
      refusal: ParticipationIssueRefusal.notCollector,
    );

    final rows = lines.map(record).toList();
    expect(rows.map((row) => row['stage']), [
      'issued',
      'handed',
      'consumed',
      'ended',
      'issued',
    ]);
    expect(rows[0]['permit'], 7);
    expect(rows[0]['granted'], isTrue);
    expect(rows[1]['permit'], 7);
    expect(rows[2]['permit'], 7);
    expect(rows[3]['permit'], 8);
    expect(rows[3]['reason'], 'ownerEnded');
    expect(rows[4].containsKey('permit'), isFalse);
    expect(rows[4]['granted'], isFalse);
    expect(rows[4]['refusal'], 'notCollector');
    expect(rows.every((row) => row['event'] == 'participation'), isTrue);
  });

  test('a failing sink cannot change a permit event', () {
    RuntimeDiagnostics.sink = (_) => throw StateError('sink');
    expect(
      () => RuntimeDiagnostics.participation(
        ParticipationStage.consumed,
        permit: 1,
      ),
      returnsNormally,
    );
  });
}
