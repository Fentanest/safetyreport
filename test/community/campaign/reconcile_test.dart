// A2-2 reconcile coverage tests (stage 1 skeleton, offline only).
//
// Covers the §7 v2 W1 list: page-level faults live in manifest_test.dart;
// here: digest mismatch via same-count-different-hash, v2/other-generation
// receipts, parse pending + retryable parse_failed, not_public-but-covered,
// takeover diff, device/account completion split, certificate gate before
// completion. A synthetic reconcile vector shapes the required/optional
// fields (contract vectors/reconcile.json arrives in stage 2 after rebase).
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/manifest.dart';
import 'package:safetyreport/community/campaign/reconcile.dart';

String k(int i) => i.toRadixString(16).padLeft(64, '0');

Map<String, ({String? raw, String? supplement, int? revision, String sourceKey})> metaOf(List<int> ids) => {
  for (final id in ids)
    'ck-$id': (raw: k(1000 + id), supplement: k(2000 + id), revision: 1, sourceKey: k(id)),
};

ReconcileReceipt parsed({int generation = 3, int protocol = 3, bool isPublic = true}) =>
    ReconcileReceipt(contentKey: '', generation: generation, protocol: protocol, parseState: 'parsed', isPublic: isPublic);

void main() {
  group('coverage rules', () {
    test('not_public but covered stays covered; pending/retryable are missing', () {
      final device = {'ck-1', 'ck-2', 'ck-3'};
      final server = {
        'ck-1': ReconcileReceipt(contentKey: 'ck-1', generation: 3, protocol: 3, parseState: 'parsed', isPublic: false),
        'ck-2': const ReconcileReceipt(contentKey: 'ck-2', generation: 3, protocol: 3, parseState: 'parse_pending', isPublic: false),
        'ck-3': const ReconcileReceipt(contentKey: 'ck-3', generation: 3, protocol: 3, parseState: 'parse_failed_retryable', isPublic: false),
      };
      final result = computeLocalCoverageEstimate(
        deviceKeys: device,
        serverByContentKey: server,
        serverKeys: {'ck-1', 'ck-2', 'ck-3'},
        approvedExclusions: {},
        previousUnmet: {},
        metaByContentKey: metaOf([1, 2, 3]),
        generation: 3,
      );
      expect(result.coveredKeys, {'ck-1'});
      expect(result.unresolvedCount, 2);
      expect(result.missing.map((m) => m.reason).toSet(), {'parse_pending', 'parse_failed'});
      expect(result.targetCount, result.coveredCount + result.approvedExclusionCount + result.unresolvedCount);
    });

    test('raw null is unresolved; v2/other-generation receipts do not cover', () {
      final result = computeLocalCoverageEstimate(
        deviceKeys: {'ck-1', 'ck-2', 'ck-3'},
        serverByContentKey: {
          'ck-2': const ReconcileReceipt(contentKey: 'ck-2', generation: 3, protocol: 2, parseState: 'parsed', isPublic: true),
          'ck-3': const ReconcileReceipt(contentKey: 'ck-3', generation: 2, protocol: 3, parseState: 'parsed', isPublic: true),
        },
        serverKeys: {'ck-2', 'ck-3'},
        approvedExclusions: {},
        previousUnmet: {},
        metaByContentKey: {
          'ck-1': (raw: null, supplement: null, revision: 1, sourceKey: k(1)),
          'ck-2': (raw: k(1002), supplement: k(2002), revision: 1, sourceKey: k(2)),
          'ck-3': (raw: k(1003), supplement: k(2003), revision: 1, sourceKey: k(3)),
        },
        generation: 3,
      );
      expect(result.coveredKeys, isEmpty);
      expect(result.unresolvedCount, 3);
      expect(result.missing.map((m) => m.reason).toSet(), containsAll(['raw_missing', 'superseded']));
    });

    test('same counts but different bytes are not complete (digest rule)', () {
      final a = campaignManifestSha(sortCampaignItemsAscii([
        CampaignItem(sourceReportKey: k(1), rawSha256: k(11), supplementSha256: k(21), contentRevision: 1, state: 'candidate', exclusionReason: null),
        CampaignItem(sourceReportKey: k(2), rawSha256: k(12), supplementSha256: k(22), contentRevision: 1, state: 'candidate', exclusionReason: null),
      ]));
      final b = campaignManifestSha(sortCampaignItemsAscii([
        CampaignItem(sourceReportKey: k(1), rawSha256: k(11), supplementSha256: k(21), contentRevision: 1, state: 'candidate', exclusionReason: null),
        CampaignItem(sourceReportKey: k(2), rawSha256: k(99), supplementSha256: k(22), contentRevision: 1, state: 'candidate', exclusionReason: null),
      ]));
      expect(a, isNot(b));
    });

    test('permanent parse failure is missing like the server (never covered)', () {
      final result = computeLocalCoverageEstimate(
        deviceKeys: {'ck-1'},
        serverByContentKey: {
          'ck-1': const ReconcileReceipt(contentKey: 'ck-1', generation: 3, protocol: 3, parseState: 'parse_failed_permanent', isPublic: false),
        },
        serverKeys: {'ck-1'},
        approvedExclusions: {},
        previousUnmet: {},
        metaByContentKey: metaOf([1]),
        generation: 3,
      );
      expect(result.coveredKeys, isEmpty);
      expect(result.unresolvedCount, 1);
      expect(result.missing.single.reason, 'parse_failed');
    });

    test('takeover diff keeps previous goals; dropped ones need source device', () {
      final diff = takeoverDiff({k(1), k(2)}, {k(2), k(3)});
      expect(diff.kept, [k(2)]);
      expect(diff.added, [k(3)]);
      expect(diff.droppedNeedsSourceDevice, [k(1)]);
      final result = computeLocalCoverageEstimate(
        deviceKeys: {k(2), k(3)}.map((s) => 'ck-$s').toSet(),
        serverByContentKey: {
          'ck-${k(2)}': ReconcileReceipt(contentKey: 'ck-${k(2)}', generation: 3, protocol: 3, parseState: 'parsed', isPublic: true),
        },
        serverKeys: {'ck-${k(2)}'},
        approvedExclusions: {},
        previousUnmet: {'ck-${k(1)}'},
        metaByContentKey: {
          'ck-${k(1)}': (raw: k(101), supplement: k(201), revision: 1, sourceKey: k(1)),
          'ck-${k(2)}': (raw: k(102), supplement: k(202), revision: 1, sourceKey: k(2)),
          'ck-${k(3)}': (raw: k(103), supplement: k(203), revision: 1, sourceKey: k(3)),
        },
        generation: 3,
      );
      expect(result.missing.map((m) => m.reason), contains('needs_source_device'));
    });

    test('device/account completion split + certificate gate', () {
      final full = computeLocalCoverageEstimate(
        deviceKeys: {'ck-1'},
        serverByContentKey: {
          'ck-1': const ReconcileReceipt(contentKey: 'ck-1', generation: 3, protocol: 3, parseState: 'parsed', isPublic: true),
        },
        serverKeys: {'ck-1'},
        approvedExclusions: {},
        previousUnmet: {},
        metaByContentKey: metaOf([1]),
        generation: 3,
      );
      expect(deviceScopeComplete(full), isTrue);
      expect(accountScopeComplete(full, {'ck-1'}), isTrue);
      expect(accountScopeComplete(full, {'ck-1', 'ck-9'}), isFalse);
      // Certificate verification is required before completion.
      expect(completeAllowed(full, certificateVerified: false), isFalse);
      expect(completeAllowed(full, certificateVerified: true), isTrue);
      final partial = computeLocalCoverageEstimate(
        deviceKeys: {'ck-1', 'ck-2'},
        serverByContentKey: {
          'ck-1': const ReconcileReceipt(contentKey: 'ck-1', generation: 3, protocol: 3, parseState: 'parsed', isPublic: true),
        },
        serverKeys: {'ck-1'},
        approvedExclusions: {},
        previousUnmet: {},
        metaByContentKey: metaOf([1, 2]),
        generation: 3,
      );
      expect(deviceScopeComplete(partial), isFalse);
      expect(completeAllowed(partial, certificateVerified: true), isFalse);
    });

    test('synthetic reconcile vector has the required shape', () {
      // Stage-1 stand-in for contract vectors/reconcile.json (stage 2 will
      // rebase onto the S1-mobile contract commit and run the real vector).
      const vector = {
        'protocol': 3,
        'campaign_generation': 3,
        'manifest_version': '11111111-1111-4111-8111-111111111111',
        'run_id': '22222222-2222-4222-8222-222222222222',
        'state': 'pending',
        'scope': 'device',
        'target_count': 2,
        'covered_count': 1,
        'approved_exclusion_count': 0,
        'unresolved_count': 1,
        'next_cursor': null,
        'missing': [
          {
            'source_report_key': 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
            'raw_sha256': 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
            'supplement_sha256': null,
            'content_revision': 1,
            'reason': 'parse_pending',
          },
        ],
        'certificate': null,
      };
      for (final field in ['protocol', 'campaign_generation', 'manifest_version', 'run_id', 'state', 'scope', 'target_count', 'covered_count', 'approved_exclusion_count', 'unresolved_count', 'next_cursor', 'missing', 'certificate']) {
        expect(vector.containsKey(field), isTrue, reason: field);
      }
      expect(vector['target_count'], (vector['covered_count'] as int) + (vector['approved_exclusion_count'] as int) + (vector['unresolved_count'] as int));
      final missing = (vector['missing'] as List).single as Map;
      expect(ReconcileReasons.parsePending, missing['reason']);
    });
  });
}
