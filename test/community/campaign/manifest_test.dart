// A2-2 manifest pages/digests/codec tests (stage 1 skeleton, offline only).
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/campaign_codec.dart';
import 'package:safetyreport/community/campaign/manifest.dart';

String k(int i) => i.toRadixString(16).padLeft(64, '0');

CampaignItem item(int i, {String state = 'candidate', String? raw}) => CampaignItem(
  sourceReportKey: k(i),
  rawSha256: raw ?? k(1000 + i),
  supplementSha256: k(2000 + i),
  contentRevision: 1,
  state: state,
  exclusionReason: null,
);

void main() {
  group('source key ASCII sort + digests', () {
    test('sort is ASCII ascending and pages are immutable', () {
      final items = [item(3), item(1), item(2)];
      final sorted = sortCampaignItemsAscii(items);
      expect([for (final e in sorted) e.sourceReportKey], [k(1), k(2), k(3)]);
      expect(() => (sorted as List)[0] = item(9), throwsUnsupportedError);
      final built = buildCampaignManifest(sortedItems: sorted, pageSize: 2, manifestVersion: '11111111-1111-4111-8111-111111111111');
      expect(built.fix.totalPages, 2);
      expect(built.fix.totalItems, 3);
      expect(built.pages[0].items.length, 2);
      expect(built.pages[1].items.length, 1);
      expect(
        built.fix.manifestSha256,
        campaignManifestSha([for (final p in built.pages) ...p.items]),
      );
    });

    test('page digest covers state/exclusion_reason; unsorted input throws', () {
      final a = [item(1), item(2)];
      final b = [
        CampaignItem(sourceReportKey: k(1), rawSha256: k(1001), supplementSha256: k(2001), contentRevision: 1, state: 'candidate', exclusionReason: null),
        CampaignItem(sourceReportKey: k(2), rawSha256: k(1002), supplementSha256: k(2002), contentRevision: 1, state: 'exclusion_requested', exclusionReason: 'user_deleted'),
      ];
      expect(campaignPageSha(a), isNot(campaignPageSha(b)));
      expect(() => buildCampaignManifest(sortedItems: [item(2), item(1)], pageSize: 10, manifestVersion: 'v'), throwsArgumentError);
      expect(
        () => buildCampaignManifest(sortedItems: [item(1), item(1)], pageSize: 10, manifestVersion: 'v'),
        throwsArgumentError,
      );
    });
  });

  group('commit validation', () {
    test('missing/duplicate/different-board/digest mismatch detected', () {
      final sorted = sortCampaignItemsAscii([item(1), item(2), item(3)]);
      final built = buildCampaignManifest(sortedItems: sorted, pageSize: 2, manifestVersion: 'v');
      expect(validateManifestCommit(fix: built.fix, received: built.pages), ManifestCommitFault.none);
      // Missing page.
      expect(
        validateManifestCommit(fix: built.fix, received: [built.pages.first]),
        isNot(ManifestCommitFault.none),
      );
      // Duplicate page.
      expect(
        validateManifestCommit(fix: built.fix, received: [built.pages.first, built.pages.first]),
        ManifestCommitFault.duplicatePage,
      );
      // Different board (tampered item) -> digest mismatch.
      final tampered = [
        CampaignPage(index: 0, items: [item(1), item(9)], pageSha256: campaignPageSha([item(1), item(9)])),
        built.pages[1],
      ];
      expect(validateManifestCommit(fix: built.fix, received: tampered), ManifestCommitFault.pageDigestMismatch);
      // Same counts, different hash -> manifest mismatch.
      final other = sortCampaignItemsAscii([item(1), item(2), item(4)]);
      final otherBuilt = buildCampaignManifest(sortedItems: other, pageSize: 2, manifestVersion: 'v');
      expect(otherBuilt.fix.totalItems, built.fix.totalItems);
      expect(otherBuilt.fix.manifestSha256, isNot(built.fix.manifestSha256));
      expect(validateManifestCommit(fix: built.fix, received: otherBuilt.pages), isNot(ManifestCommitFault.none));
    });
  });

  group('codec skeleton', () {
    test('campaign routes sign; other routes rejected; signature shape checked', () {
      final body = <String, Object?>{'protocol': 3, 'page': 0};
      final bytes = campaignSigningBytes(campaignManifestRoute, body);
      expect(bytes, isNotEmpty);
      expect(campaignDigest(campaignManifestRoute, body), hasLength(64));
      expect(() => campaignSigningBytes('/community-ingest-v3', body), throwsFormatException);
      expect(isValidCampaignSignatureString('A' * 86), isTrue);
      expect(isValidCampaignSignatureString('short'), isFalse);
      // DER round-trip shape: invalid DER rejected strictly.
      expect(() => campaignP1363FromDer([0x30, 0x02, 0x02, 0x01]), throwsFormatException);
    });

    test('previous unmet goals are preserved', () {
      expect(carryUnmetGoals({k(1), k(2)}, {k(2), k(3)}), [k(1)]);
    });
  });
}
