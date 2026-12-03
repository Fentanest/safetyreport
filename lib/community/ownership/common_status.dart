import 'dart:convert';
import 'admission.dart' show AccountUploadControl, ownershipUploadKey;

/// D88 final contract (server 8ac117f6): authenticated own status v2.
/// Closed DTOs; anything unknown or inconsistent is NOT an admission basis.
final _decimal = RegExp(r'^(0|[1-9][0-9]{0,18})$');
final _uuid = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
);
final _utc = RegExp(r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,6})?Z$');

Never _bad() => throw const FormatException('ownership_status_invalid');

Map _closed(Object? raw, Set<String> keys) {
  if (raw is! Map ||
      raw.length != keys.length ||
      !raw.keys.every((k) => keys.contains(k))) {
    _bad();
  }
  return raw;
}

String _dec(Object? v) => v is String && _decimal.hasMatch(v) ? v : _bad();
String _id(Object? v) => v is String && _uuid.hasMatch(v) ? v : _bad();
String? _idOrNull(Object? v) => v == null ? null : _id(v);
String _at(Object? v) =>
    v is String && _utc.hasMatch(v) && DateTime.tryParse(v) != null
    ? v
    : _bad();

/// Own report only. Never the other party or an alias closure.
class OwnershipReportRef {
  const OwnershipReportRef(this.sourceReportKey, this.reportNumber);
  final String sourceReportKey;
  final String? reportNumber;
  static OwnershipReportRef parse(Object? raw) {
    final m = _closed(raw, {
      'source_system',
      'source_report_key',
      'report_number',
    });
    final key = m['source_report_key'], number = m['report_number'];
    if (m['source_system'] != 'safetyreport' ||
        key is! String ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(key) ||
        (number != null &&
            (number is! String ||
                !RegExp(r'^SPP-[0-9]{4,6}-[0-9]{6,8}$').hasMatch(number)))) {
      _bad();
    }
    return OwnershipReportRef(key, number as String?);
  }

  Map<String, Object?> toJson() => {
    'source_system': 'safetyreport',
    'source_report_key': sourceReportKey,
    'report_number': reportNumber,
  };
}

class OwnershipExclusion {
  const OwnershipExclusion(this.id, this.ref, this.revision, this.createdAt);
  final String id, revision, createdAt;
  final OwnershipReportRef ref;
  static OwnershipExclusion parse(Object? raw) {
    final m = _closed(raw, {
      'exclusion_id',
      'report_ref',
      'reason',
      'revision',
      'created_at',
    });
    if (m['reason'] != 'operator_excluded') _bad();
    return OwnershipExclusion(
      _id(m['exclusion_id']),
      OwnershipReportRef.parse(m['report_ref']),
      _dec(m['revision']),
      _at(m['created_at']),
    );
  }

  Map<String, Object?> toJson() => {
    'exclusion_id': id,
    'report_ref': ref.toJson(),
    'reason': 'operator_excluded',
    'revision': revision,
    'created_at': createdAt,
  };
}

/// A report the server could not re-queue from its own stored raw: the app
/// re-reads it through the NORMAL source path. Idempotent on [revision].
class OwnershipReupload {
  const OwnershipReupload(
    this.id,
    this.ref,
    this.contentRevision,
    this.revision,
    this.createdAt,
  );
  final String id, contentRevision, revision, createdAt;
  final OwnershipReportRef ref;
  static OwnershipReupload parse(Object? raw) {
    final m = _closed(raw, {
      'reupload_id',
      'report_ref',
      'content_revision',
      'identity_version',
      'reason',
      'revision',
      'created_at',
    });
    if (m['identity_version'] != 1 || m['reason'] != 'operator_award_to_b') {
      _bad();
    }
    return OwnershipReupload(
      _id(m['reupload_id']),
      OwnershipReportRef.parse(m['report_ref']),
      _dec(m['content_revision']),
      _dec(m['revision']),
      _at(m['created_at']),
    );
  }

  Map<String, Object?> toJson() => {
    'reupload_id': id,
    'report_ref': ref.toJson(),
    'content_revision': contentRevision,
    'identity_version': 1,
    'reason': 'operator_award_to_b',
    'revision': revision,
    'created_at': createdAt,
  };
}

const ownershipResolutionKinds = {
  'hold',
  'release_only',
  'exclude_both',
  'award_to_a',
  'award_to_b',
  'move_account',
  'suspend_forged_account',
};

class OwnershipStatusPage {
  OwnershipStatusPage._({
    required this.accountUpload,
    required this.exclusionsRevision,
    required this.exclusions,
    required this.nextExclusionId,
    required this.hasMore,
    required this.latestKind,
    required this.reuploads,
    required this.nextReuploadId,
  });
  final Object? accountUpload; // validated by AccountUploadControl.parse
  final String exclusionsRevision;
  final List<OwnershipExclusion> exclusions;
  final String? nextExclusionId, nextReuploadId, latestKind;
  final bool hasMore;
  final List<OwnershipReupload> reuploads;

  /// Returns null when the server answered `ready:false` (stub): that is
  /// never admission evidence.
  static OwnershipStatusPage? parse(Object? raw) {
    if (raw is! Map || raw['ready'] == false) {
      if (raw is Map && raw['ready'] == false) return null;
      _bad();
    }
    final m = _closed(raw, {
      'protocol',
      'ownership_resolution_version',
      'ready',
      'account_upload',
      'exclusions_revision',
      'exclusions',
      'next_exclusion_id',
      'has_more',
      'latest_resolution',
      'reupload_required',
      'next_reupload_id',
    });
    final ex = m['exclusions'],
        re = m['reupload_required'],
        more = m['has_more'];
    if (m['protocol'] != 3 ||
        m['ownership_resolution_version'] != 2 ||
        m['ready'] != true ||
        ex is! List ||
        re is! List ||
        ex.length > 100 ||
        re.length > 100 ||
        more is! bool) {
      _bad();
    }
    String? kind;
    final latest = m['latest_resolution'];
    if (latest != null) {
      final l = _closed(latest, {'kind', 'revision', 'resolved_at'});
      if (!ownershipResolutionKinds.contains(l['kind'])) _bad();
      _dec(l['revision']);
      _at(l['resolved_at']);
      kind = l['kind'] as String;
    }
    final nextEx = _idOrNull(m['next_exclusion_id']);
    final nextRe = _idOrNull(m['next_reupload_id']);
    if (more != (nextEx != null || nextRe != null)) _bad();
    return OwnershipStatusPage._(
      accountUpload: m['account_upload'],
      exclusionsRevision: _dec(m['exclusions_revision']),
      exclusions: ex.map(OwnershipExclusion.parse).toList(),
      nextExclusionId: nextEx,
      hasMore: more,
      latestKind: kind,
      reuploads: re.map(OwnershipReupload.parse).toList(),
      nextReuploadId: nextRe,
    );
  }
}

class OwnershipSnapshotChanged implements Exception {
  const OwnershipSnapshotChanged();
}

/// A COMPLETE snapshot. Only [OwnershipSnapshotCollector] builds one.
class OwnershipSnapshot {
  const OwnershipSnapshot(
    this.revision,
    this.accountUpload,
    this.exclusions,
    this.reuploads,
  );
  final String revision;
  final Object? accountUpload;
  final List<OwnershipExclusion> exclusions;
  final List<OwnershipReupload> reuploads;

  Set<String> get excludedKeys => {
    for (final e in exclusions) e.ref.sourceReportKey,
  };

  Map<String, Object?> toJson() => {
    'revision': revision,
    'exclusions': [for (final e in exclusions) e.toJson()],
    'reuploads': [for (final r in reuploads) r.toJson()],
  };

  static OwnershipSnapshot fromStored(Object? raw, Object? accountUpload) {
    final m = _closed(raw, {'revision', 'exclusions', 'reuploads'});
    final ex = m['exclusions'], re = m['reuploads'];
    if (ex is! List || re is! List) _bad();
    return OwnershipSnapshot(
      _dec(m['revision']),
      accountUpload,
      ex.map(OwnershipExclusion.parse).toList(),
      re.map(OwnershipReupload.parse).toList(),
    );
  }

  String get compact => jsonEncode(toJson());
}

/// The initial empty snapshot for this database and account records no
/// restrictions or reuploads. All three cache slots must agree.
Set<String> initialOwnershipCacheKeys(
  Map<String, String> meta,
  String database,
  String owner,
) {
  final key = ownershipUploadKey(database, owner);
  final snapshotKey = '$key:snapshot';
  final stampKey = '$key:snapshot_meta';
  final rawControl = meta[key];
  final rawSnapshot = meta[snapshotKey];
  final rawStamp = meta[stampKey];
  if (rawControl == null || rawSnapshot == null || rawStamp == null) {
    return const {};
  }
  try {
    final control = AccountUploadControl.parse(jsonDecode(rawControl));
    final snapshot = OwnershipSnapshot.fromStored(
      jsonDecode(rawSnapshot),
      null,
    );
    final stamp = _closed(jsonDecode(rawStamp), {'at_ms', 'control'});
    final at = stamp['at_ms'];
    if (!control.blocked &&
        control.revision == BigInt.zero &&
        snapshot.revision == '0' &&
        snapshot.exclusions.isEmpty &&
        snapshot.reuploads.isEmpty &&
        at is int &&
        at >= 0 &&
        stamp['control'] == '0') {
      return {key, snapshotKey, stampKey};
    }
  } on FormatException {
    // An invalid cache cannot establish that there is no ownership work.
  }
  return const {};
}

typedef OwnershipPageFetch =
    Future<OwnershipStatusPage?> Function({
      required String? snapshotRevision,
      required String? afterExclusionId,
      required String? afterReuploadId,
    });

/// Pages the snapshot with ONE revision. A revision change (or the server's
/// ownership_snapshot_changed, thrown by [fetch] as [OwnershipSnapshotChanged])
/// discards everything and restarts, at most [maxRestarts] times. Unknown,
/// not-ready, duplicate or non-advancing pages yield null (no admission).
class OwnershipSnapshotCollector {
  OwnershipSnapshotCollector(
    this.fetch, {
    this.maxRestarts = 2,
    this.maxPages = 50,
  });
  final OwnershipPageFetch fetch;
  final int maxRestarts, maxPages;

  Future<OwnershipSnapshot?> collect() async {
    for (var attempt = 0; attempt <= maxRestarts; attempt++) {
      try {
        final result = await _once();
        if (result != null) return result;
        return null;
      } on OwnershipSnapshotChanged {
        continue;
      }
    }
    return null;
  }

  Future<OwnershipSnapshot?> _once() async {
    String? revision, afterEx, afterRe;
    Object? account;
    AccountUploadControl? best;
    final ex = <OwnershipExclusion>[], re = <OwnershipReupload>[];
    final seenEx = <String>{}, seenRe = <String>{};
    for (var page = 0; page < maxPages; page++) {
      final p = await fetch(
        snapshotRevision: revision,
        afterExclusionId: afterEx,
        afterReuploadId: afterRe,
      );
      if (p == null) return null;
      if (revision != null && p.exclusionsRevision != revision) {
        throw const OwnershipSnapshotChanged();
      }
      revision = p.exclusionsRevision;
      // The account control can move between pages independently of the lists.
      // Keep the highest revision seen (a blocked control wins a tie), so a
      // later blocked page is never replaced by the first allowed one.
      final control = AccountUploadControl.parse(p.accountUpload);
      if (best == null ||
          control.revision > best.revision ||
          (control.revision == best.revision &&
              control.blocked &&
              !best.blocked)) {
        best = control;
        account = p.accountUpload;
      }
      for (final e in p.exclusions) {
        if (!seenEx.add(e.id)) return null;
        ex.add(e);
      }
      for (final r in p.reuploads) {
        if (!seenRe.add(r.id)) return null;
        re.add(r);
      }
      if (!p.hasMore) {
        return OwnershipSnapshot(revision, account, ex, re);
      }
      // The server keeps an exhausted list's cursor while the OTHER list has
      // more, so one cursor may stay put. Only when NEITHER advances is the
      // paging stuck.
      final nextEx = p.nextExclusionId ?? afterEx;
      final nextRe = p.nextReuploadId ?? afterRe;
      if (nextEx == afterEx && nextRe == afterRe) return null;
      afterEx = nextEx;
      afterRe = nextRe;
    }
    return null;
  }
}
