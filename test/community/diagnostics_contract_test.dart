import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/diagnostics/canonical_diagnostics.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption_intake.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/reconfirmation/official_account_reconfirmation.dart';

void main() {
  const root = 'contracts/diagnostics-v1';
  test('diagnostics copy matches the owning manifest byte for byte', () {
    final expected = <String>{'MANIFEST.sha256'};
    for (final line in File('$root/MANIFEST.sha256').readAsLinesSync()) {
      final split = line.indexOf('  ');
      final name = line.substring(split + 2).replaceFirst(RegExp(r'^\./'), '');
      expected.add(name);
      expect(
        sha256.convert(File('$root/$name').readAsBytesSync()).toString(),
        line.substring(0, split),
        reason: name,
      );
    }
    expect(
      Directory(root)
          .listSync(recursive: true)
          .whereType<File>()
          .map((f) => f.path.substring(root.length + 1))
          .toSet(),
      expected,
    );
  });
  final vectors =
      jsonDecode(File('$root/vectors/requests.json').readAsStringSync()) as Map;
  for (final row in vectors['valid'] as List) {
    test('diagnostics canonical bytes: ${row['name']}', () {
      final bytes = utf8.encode(canonicalDiagnostics(row['request']));
      expect(sha256.convert(bytes).toString(), row['canonical_sha256']);
    });
  }
  test('maintenance diagnostics expose only the group and its decision', () {
    final lines = <String>[];
    final sink = RuntimeDiagnostics.sink;
    RuntimeDiagnostics.sink = lines.add;
    addTearDown(() => RuntimeDiagnostics.sink = sink);
    for (final reason in const [
      ReconfirmationReason.maintenanceMatch,
      ReconfirmationReason.maintenanceMismatch,
      ReconfirmationReason.maintenanceUnreadable,
    ]) {
      RuntimeDiagnostics.reconfirmation(
        ReconfirmationStage.maintenanceSecure,
        reason,
      );
    }
    final records = lines.map(
      (line) =>
          jsonDecode(line.substring(RuntimeDiagnostics.tag.length + 1)) as Map,
    );
    expect(records.map((record) => record['code']), [
      'maintenance_match',
      'maintenance_mismatch',
      'maintenance_unreadable',
    ]);
    for (final record in records) {
      expect(record['phase'], 'maintenanceSecure');
      expect(
        record.keys,
        unorderedEquals([
          'v',
          'pid',
          'source',
          'seq',
          'event',
          'stage',
          'code',
          'phase',
        ]),
      );
    }
  });

  test('reconfirmation evidence emits fixed codes without source values', () {
    final lines = <String>[];
    final sink = RuntimeDiagnostics.sink;
    RuntimeDiagnostics.sink = lines.add;
    addTearDown(() => RuntimeDiagnostics.sink = sink);
    const fixtureValue = 'private fixture account and stored row';
    const reasons = {
      ReconfirmationReason.prefs: 'evidence_prefs',
      ReconfirmationReason.secure: 'evidence_secure',
      ReconfirmationReason.authConfig: 'evidence_auth_config',
      ReconfirmationReason.session: 'evidence_session',
      ReconfirmationReason.connection: 'evidence_connection',
      ReconfirmationReason.meta: 'evidence_meta',
      ReconfirmationReason.approval: 'evidence_approval',
      ReconfirmationReason.authority: 'evidence_authority',
      ReconfirmationReason.fence: 'evidence_fence',
      ReconfirmationReason.denial: 'evidence_denial',
      ReconfirmationReason.context: 'evidence_context',
      ReconfirmationReason.binding: 'evidence_binding',
      ReconfirmationReason.history: 'evidence_history',
      ReconfirmationReason.originalBytes: 'evidence_original_bytes',
    };
    for (final reason in reasons.keys) {
      final failure = ReconfirmationLocalRejected(
        ReconfirmationLocalFailure.evidence,
        reason,
      );
      final result = ReconfirmationResult.fromFailure(failure);
      expect(result.outcome, ReconfirmationOutcome.evidence);
      result.report(ReconfirmationStage.continuePreparation, error: failure);
    }
    const invalid = FormatException(fixtureValue, fixtureValue);
    final result = ReconfirmationResult.fromFailure(invalid);
    expect(result.outcome, ReconfirmationOutcome.evidence);
    result.report(ReconfirmationStage.continuePreparation, error: invalid);
    final records = lines.map(
      (line) =>
          jsonDecode(line.substring(RuntimeDiagnostics.tag.length + 1))
              as Map<String, dynamic>,
    );
    expect(records.map((record) => record['code']), [
      ...reasons.values,
      'evidence_format',
    ]);
    for (final record in records) {
      expect(record['event'], 'reconfirmation');
      expect(record['stage'], 'result');
      expect(record['phase'], 'continuePreparation');
      expect(
        record.keys,
        unorderedEquals([
          'v',
          'pid',
          'source',
          'seq',
          'event',
          'stage',
          'phase',
          'code',
        ]),
      );
    }
    expect(lines.join(), isNot(contains(fixtureValue)));
  });

  test('a queue rejection names the closed condition without row values', () {
    final lines = <String>[];
    final sink = RuntimeDiagnostics.sink;
    RuntimeDiagnostics.sink = lines.add;
    addTearDown(() => RuntimeDiagnostics.sink = sink);
    for (final reason in ReconfirmationQueueReason.values) {
      RuntimeDiagnostics.reconfirmation(
        ReconfirmationStage.maintenanceAccess,
        ReconfirmationReason.maintenanceMismatch,
        accessMismatch: ReconfirmationAccessMismatch.outboxScope,
        queueReason: reason,
      );
    }
    final records = lines.map(
      (line) =>
          jsonDecode(line.substring(RuntimeDiagnostics.tag.length + 1)) as Map,
    );
    expect(
      records.map((record) => record['reason']),
      everyElement('outbox_scope'),
    );
    expect(records.map((record) => record['queue']), [
      for (final reason in ReconfirmationQueueReason.values) reason.code,
    ]);
    for (final record in records) {
      expect(
        record.keys,
        unorderedEquals([
          'v',
          'pid',
          'source',
          'seq',
          'event',
          'stage',
          'phase',
          'code',
          'reason',
          'queue',
        ]),
      );
    }
  });

  test('floats cannot enter a diagnostics digest', () {
    expect(() => canonicalDiagnostics({'value': 1.5}), throwsFormatException);
  });
}
