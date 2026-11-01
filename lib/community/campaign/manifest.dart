// Campaign manifest pages and digests (A2-2, stage 1 skeleton).
//
// Rules (contract README): at start the board fixes manifest_version,
// total item/page counts and the full digest. Items are sorted by
// source_report_key ASCII ascending with no duplicates. page_sha256 covers
// the FULL items including state/exclusion_reason; manifest_sha256 covers
// the concatenation of page items as ONE array (never page-string concat).
library;

import 'campaign_codec.dart';

const campaignItemStates = [
  'candidate',
  'raw_missing',
  'raw_corrupt',
  'unresolved',
  'exclusion_requested',
];

const campaignExclusionReasons = [
  'user_deleted',
  'policy_ineligible',
  'source_gone',
  'invalid_old_id',
];

final _hex64 = RegExp(r'^[0-9a-f]{64}$');

class CampaignItem {
  CampaignItem({
    required this.sourceReportKey,
    required this.rawSha256,
    required this.supplementSha256,
    required this.contentRevision,
    required this.state,
    required this.exclusionReason,
  }) {
    if (!_hex64.hasMatch(sourceReportKey)) {
      throw ArgumentError('sourceReportKey must be 64 hex chars');
    }
    if (rawSha256 != null && !_hex64.hasMatch(rawSha256!)) {
      throw ArgumentError('rawSha256 must be 64 hex or null');
    }
    if (supplementSha256 != null && !_hex64.hasMatch(supplementSha256!)) {
      throw ArgumentError('supplementSha256 must be 64 hex or null');
    }
    if (contentRevision < 1) {
      throw ArgumentError('contentRevision must be >= 1');
    }
    if (!campaignItemStates.contains(state)) {
      throw ArgumentError('unknown state $state');
    }
    if (exclusionReason != null &&
        !campaignExclusionReasons.contains(exclusionReason)) {
      throw ArgumentError('unknown exclusionReason $exclusionReason');
    }
  }

  final String sourceReportKey;
  final String? rawSha256;
  final String? supplementSha256;
  final int contentRevision;
  final String state;
  final String? exclusionReason;

  Map<String, Object?> toJson() => {
    'source_report_key': sourceReportKey,
    'raw_sha256': rawSha256,
    'supplement_sha256': supplementSha256,
    'content_revision': contentRevision,
    'state': state,
    'exclusion_reason': exclusionReason,
  };

  static CampaignItem fromJson(Map<String, Object?> json) => CampaignItem(
    sourceReportKey: json['source_report_key'] as String,
    rawSha256: json['raw_sha256'] as String?,
    supplementSha256: json['supplement_sha256'] as String?,
    contentRevision: (json['content_revision'] as num).toInt(),
    state: json['state'] as String,
    exclusionReason: json['exclusion_reason'] as String?,
  );
}

/// ASCII (code-unit) ascending sort by source_report_key. Returns a new
/// immutable list; input order is irrelevant.
List<CampaignItem> sortCampaignItemsAscii(List<CampaignItem> items) {
  final sorted = List<CampaignItem>.from(items)
    ..sort((a, b) => a.sourceReportKey.compareTo(b.sourceReportKey));
  return List.unmodifiable(sorted);
}

String campaignPageSha(List<CampaignItem> pageItems) =>
    campaignCanonicalDigest([for (final item in pageItems) item.toJson()]);

String campaignManifestSha(List<CampaignItem> allSortedItems) =>
    campaignCanonicalDigest([for (final item in allSortedItems) item.toJson()]);

class CampaignManifestFix {
  const CampaignManifestFix({
    required this.manifestVersion,
    required this.totalPages,
    required this.totalItems,
    required this.manifestSha256,
    required this.pageShas,
  });

  final String manifestVersion;
  final int totalPages;
  final int totalItems;
  final String manifestSha256;
  final List<String> pageShas;
}

class CampaignPage {
  const CampaignPage({
    required this.index,
    required this.items,
    required this.pageSha256,
  });

  final int index;
  final List<CampaignItem> items;
  final String pageSha256;
}

/// Builds immutable pages from the fixed board. Throws on duplicate keys
/// or unsorted input (callers must sort first; the check guards wire bugs).
({List<CampaignPage> pages, CampaignManifestFix fix}) buildCampaignManifest({
  required List<CampaignItem> sortedItems,
  required int pageSize,
  required String manifestVersion,
}) {
  if (pageSize < 1 || pageSize > 500) {
    throw ArgumentError('pageSize must be 1..500');
  }
  for (var i = 1; i < sortedItems.length; i++) {
    if (sortedItems[i - 1].sourceReportKey.compareTo(sortedItems[i].sourceReportKey) >= 0) {
      throw ArgumentError('items must be strictly ASCII-sorted with no duplicates');
    }
  }
  final pages = <CampaignPage>[];
  for (var start = 0; start < sortedItems.length || pages.isEmpty; start += pageSize) {
    final end = (start + pageSize).clamp(0, sortedItems.length);
    final slice = List<CampaignItem>.unmodifiable(sortedItems.sublist(start, end));
    pages.add(
      CampaignPage(
        index: pages.length,
        items: slice,
        pageSha256: campaignPageSha(slice),
      ),
    );
    if (start + pageSize >= sortedItems.length) break;
  }
  final fix = CampaignManifestFix(
    manifestVersion: manifestVersion,
    totalPages: pages.length,
    totalItems: sortedItems.length,
    manifestSha256: campaignManifestSha(sortedItems),
    pageShas: [for (final page in pages) page.pageSha256],
  );
  return (pages: List.unmodifiable(pages), fix: fix);
}

enum ManifestCommitFault {
  none,
  missingPage,
  duplicatePage,
  pageCountMismatch,
  itemCountMismatch,
  pageDigestMismatch,
  manifestDigestMismatch,
  unsortedOrDuplicateKey,
}

/// Validates a received page set against the fixed board without any I/O.
ManifestCommitFault validateManifestCommit({
  required CampaignManifestFix fix,
  required List<CampaignPage> received,
}) {
  if (received.length != fix.totalPages) {
    final indexes = received.map((p) => p.index).toList();
    if (indexes.toSet().length != indexes.length) {
      return ManifestCommitFault.duplicatePage;
    }
    final sorted = List<int>.from(indexes)..sort();
    for (var i = 0; i < sorted.length; i++) {
      if (sorted[i] != i) return ManifestCommitFault.missingPage;
    }
    return ManifestCommitFault.pageCountMismatch;
  }
  final indexes = received.map((p) => p.index).toList();
  if (indexes.toSet().length != indexes.length) {
    return ManifestCommitFault.duplicatePage;
  }
  final ordered = List<CampaignPage>.from(received)
    ..sort((a, b) => a.index.compareTo(b.index));
  for (var i = 0; i < ordered.length; i++) {
    if (ordered[i].index != i) return ManifestCommitFault.missingPage;
    if (ordered[i].pageSha256 != campaignPageSha(ordered[i].items)) {
      return ManifestCommitFault.pageDigestMismatch;
    }
    if (ordered[i].pageSha256 != fix.pageShas[i]) {
      return ManifestCommitFault.pageDigestMismatch;
    }
  }
  final all = [for (final page in ordered) ...page.items];
  if (all.length != fix.totalItems) return ManifestCommitFault.itemCountMismatch;
  for (var i = 1; i < all.length; i++) {
    if (all[i - 1].sourceReportKey.compareTo(all[i].sourceReportKey) >= 0) {
      return ManifestCommitFault.unsortedOrDuplicateKey;
    }
  }
  if (campaignManifestSha(all) != fix.manifestSha256) {
    // Same counts but different bytes (e.g. same item count, other hash).
    return ManifestCommitFault.manifestDigestMismatch;
  }
  return ManifestCommitFault.none;
}

/// Previous-writer unmet goals survive into the new run: anything not
/// present in the current board stays pending as needing the source device.
List<String> carryUnmetGoals(Set<String> previousUnmet, Set<String> currentKeys) =>
    previousUnmet.difference(currentKeys).toList()..sort();
