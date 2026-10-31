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
      final view = reconcileCompletionView(vector('owned_and_foreign_covered'), certificateVerified: true);
      expect(view.deviceComplete, isTrue);
      expect(view.accountComplete, isTrue);
      expect(view.completionAllowed, isTrue);
      // Same vector without verification never completes.
      expect(
        reconcileCompletionView(vector('owned_and_foreign_covered'), certificateVerified: false).completionAllowed,
        isFalse,
      );
    });

    test('device_complete_account_pending: split scopes, no completion without cert', () {
      final response = vector('device_complete_account_pending');
      final view = reconcileCompletionView(response, certificateVerified: true);
      expect(view.deviceComplete, isTrue);
      expect(view.accountComplete, isFalse);
      // Top-level certificate is null: nothing may complete.
      expect(response['certificate'], isNull);
      expect(view.completionAllowed, isFalse);
      final missing = (response['missing'] as List).single as Map;
      expect(missing['reason'], 'needs_source_device');
    });

    test('approved_exclusion_only: completed_with_gaps with a verified cert', () {
      final response = vector('approved_exclusion_only');
      expect((response['certificate'] as Map)['status'], 'completed_with_gaps');
      final view = reconcileCompletionView(response, certificateVerified: true);
      expect(view.deviceComplete, isTrue);
      expect(view.accountComplete, isTrue);
      expect(view.completionAllowed, isTrue);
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
