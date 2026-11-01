// Stage-2 reconcile client tests: real contract vectors + device block +
// cursor pattern + certificate gate (offline, no HTTP).
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/reconcile_client.dart';

Map<String, Object?> vector(String name) {
  final rows =
      jsonDecode(File('contracts/community-ingest-v3/vectors/reconcile.json').readAsStringSync()) as List;
  return ((rows.firstWhere((r) => (r as Map)['name'] == name) as Map)['response'] as Map)
      .cast<String, Object?>();
}

Map<String, Object?> copyOf(Map<String, Object?> m) =>
    (jsonDecode(jsonEncode(m)) as Map).cast<String, Object?>();

void main() {
  group('contract vectors', () {
    test('all reconcile vectors validate with no fault', () {
      for (final name in ['owned_and_foreign_covered', 'device_complete_account_pending', 'approved_exclusion_only']) {
        expect(validateReconcileResponse(vector(name)), ReconcileClientFault.none, reason: name);
      }
    });

    test('owned_and_foreign_covered: device+account complete, cert consistent', () {
      final view = reconcileCompletionView(
        vector('owned_and_foreign_covered'),
        deviceCertificateVerified: true,
        accountCertificateVerified: true,
      );
      expect(view.deviceComplete, isTrue);
      expect(view.accountComplete, isTrue);
      expect(view.deviceCompletionAllowed, isTrue);
      expect(view.accountCompletionAllowed, isTrue);
      expect(view.completionAllowed, isTrue);
      // Same vector without verification never completes.
      expect(
        reconcileCompletionView(
          vector('owned_and_foreign_covered'),
          deviceCertificateVerified: false,
          accountCertificateVerified: false,
        ).completionAllowed,
        isFalse,
      );
    });

    test('device_complete_account_pending: device allowed, account not', () {
      final response = vector('device_complete_account_pending');
      expect(response['certificate'], isNull);
      final view = reconcileCompletionView(
        response,
        deviceCertificateVerified: true,
        accountCertificateVerified: true,
      );
      expect(view.deviceComplete, isTrue);
      expect(view.accountComplete, isFalse);
      // Device has its own scope=device certificate: the device run may
      // finish even while account stays pending (P2-1).
      expect(view.deviceCompletionAllowed, isTrue);
      expect(view.accountCompletionAllowed, isFalse);
      expect(view.completionAllowed, isTrue);
      // Without device verification the device run waits too.
      expect(
        reconcileCompletionView(
          response,
          deviceCertificateVerified: false,
          accountCertificateVerified: true,
        ).deviceCompletionAllowed,
        isFalse,
      );
      final missing = (response['missing'] as List).single as Map;
      expect(missing['reason'], 'needs_source_device');
    });

    test('approved_exclusion_only: completed_with_gaps with a verified cert', () {
      final response = vector('approved_exclusion_only');
      expect((response['certificate'] as Map)['status'], 'completed_with_gaps');
      final view = reconcileCompletionView(
        response,
        deviceCertificateVerified: true,
        accountCertificateVerified: true,
      );
      expect(view.deviceComplete, isTrue);
      expect(view.accountComplete, isTrue);
      expect(view.deviceCompletionAllowed, isTrue);
      expect(view.accountCompletionAllowed, isTrue);
    });

    test('certificate binds to this run and board (P3-1)', () {
      final response = vector('owned_and_foreign_covered');
      final cert = (response['certificate'] as Map).cast<String, Object?>();
      expect(
        certificateBindingMatches(
          cert,
          accountId: '00000000-0000-4000-8000-000000000001',
          datasetKey: 'a' * 64,
          manifestSha256: 'b' * 64,
          runId: '00000000-0000-4000-8000-000000000001',
          generation: 1,
          manifestVersion: '00000000-0000-4000-8000-000000000001',
        ),
        isTrue,
      );
      // Another run's certificate never counts.
      expect(
        certificateBindingMatches(
          cert,
          accountId: '00000000-0000-4000-8000-000000000001',
          datasetKey: 'a' * 64,
          manifestSha256: 'b' * 64,
          runId: '00000000-0000-4000-8000-000000000002',
          generation: 1,
          manifestVersion: '00000000-0000-4000-8000-000000000001',
        ),
        isFalse,
      );
      // Another board's certificate never counts.
      expect(
        certificateBindingMatches(
          cert,
          accountId: '00000000-0000-4000-8000-000000000001',
          datasetKey: 'a' * 64,
          manifestSha256: 'c' * 64,
          runId: '00000000-0000-4000-8000-000000000001',
          generation: 1,
          manifestVersion: '00000000-0000-4000-8000-000000000001',
        ),
        isFalse,
      );
    });

    test('absent device block is allowed: device verdict unavailable (P3-3)', () {
      final response = copyOf(vector('owned_and_foreign_covered'))..remove('device');
      expect(validateReconcileResponse(response), ReconcileClientFault.none);
      final view = reconcileCompletionView(
        response,
        deviceCertificateVerified: true,
        accountCertificateVerified: true,
      );
      expect(view.deviceComplete, isFalse);
      expect(view.deviceCompletionAllowed, isFalse);
      expect(view.accountComplete, isTrue);
      expect(view.accountCompletionAllowed, isTrue);
    });
  });

  group('cursor pattern', () {
    test('request cursor: null or 64hex only', () {
      expect(isValidReconcileRequestCursor(null), isTrue);
      expect(isValidReconcileRequestCursor('a' * 64), isTrue);
      expect(isValidReconcileRequestCursor('A' * 64), isFalse);
      expect(isValidReconcileRequestCursor('short'), isFalse);
      expect(isValidReconcileRequestCursor(''), isFalse);
      expect(isValidReconcileRequestCursor('g' * 64), isFalse);
    });

    test('response cursor is opaque and echoed back untouched', () {
      expect(isValidReconcileResponseCursor(null), isTrue);
      expect(isValidReconcileResponseCursor('opaque-server-token.1'), isTrue);
      expect(isValidReconcileResponseCursor(''), isFalse);
      expect(isValidReconcileResponseCursor('x' * 201), isFalse);
      final tampered = copyOf(vector('owned_and_foreign_covered'))..['next_cursor'] = '';
      expect(validateReconcileResponse(tampered), ReconcileClientFault.badCursor);
    });

    test('tampered counts / cert mismatch / no-cert-complete are rejected', () {
      final badCounts = copyOf(vector('owned_and_foreign_covered'))..['covered_count'] = 1;
      expect(validateReconcileResponse(badCounts), ReconcileClientFault.countsMismatch);
      final badDevice = copyOf(vector('owned_and_foreign_covered'));
      (badDevice['device'] as Map)['state'] = 'ready';
      expect(validateReconcileResponse(badDevice), ReconcileClientFault.badDevice);
      final certMismatch = copyOf(vector('owned_and_foreign_covered'));
      ((certMismatch['certificate'] as Map))['covered_count'] = 1;
      expect(validateReconcileResponse(certMismatch), ReconcileClientFault.badCertificate);
      // Device certificate naming another run is rejected (shape is not enough).
      final deviceCertRun = copyOf(vector('owned_and_foreign_covered'));
      (((deviceCertRun['device'] as Map)['certificate']) as Map)['run_id'] =
          '00000000-0000-4000-8000-000000000002';
      expect(validateReconcileResponse(deviceCertRun), ReconcileClientFault.badDevice);
      // Device certificate disagreeing with the device block counts is rejected.
      final deviceCertCounts = copyOf(vector('owned_and_foreign_covered'));
      (((deviceCertCounts['device'] as Map)['certificate']) as Map)['covered_count'] = 1;
      expect(validateReconcileResponse(deviceCertCounts), ReconcileClientFault.badDevice);
      // Response claiming complete while unresolved != 0 is inconsistent.
      final inconsistent = copyOf(vector('device_complete_account_pending'))
        ..['state'] = 'complete'
        ..['certificate'] = (vector('owned_and_foreign_covered')['certificate'] as Map);
      expect(validateReconcileResponse(inconsistent), isNot(ReconcileClientFault.none));
    });
  });

  group('contract integrity', () {
    test('contracts/community-ingest-v3 matches MANIFEST.sha256', () {
      const root = 'contracts/community-ingest-v3';
      final listed = <String>{};
      for (final line in File('$root/MANIFEST.sha256').readAsLinesSync()) {
        final split = line.indexOf('  ');
        final name = line.substring(split + 2).replaceFirst(RegExp(r'^\./'), '');
        listed.add(name);
        expect(
          sha256.convert(File('$root/$name').readAsBytesSync()).toString(),
          line.substring(0, split),
          reason: name,
        );
      }
      final actual = Directory(root)
          .listSync(recursive: true)
          .whereType<File>()
          .map((f) => f.path.substring(root.length + 1))
          .where((p) => p != 'MANIFEST.sha256')
          .toSet();
      expect(actual, listed);
    });
  });
}
