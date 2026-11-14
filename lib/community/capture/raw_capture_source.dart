import 'dart:convert';
import 'dart:typed_data';
import '../../services/local_db_service.dart';
import '../../services/raw_detail.dart' as stored;
import '../community_store.dart';
import 'raw_ingest.dart';

enum RawSnapshotState { ready, missing, corrupt, unsupported, unavailable }

class RawSnapshotLoad {
  const RawSnapshotLoad(this.state, [this.snapshot]);
  final RawSnapshotState state;
  final Map<String, Object?>? snapshot;
}

Future<Map<String, Object?>?> storedRawSnapshot(
  String id, {
  Map<String, Object?> fields = const {},
}) async {
  return (await loadStoredRawSnapshot(id, fields: fields)).snapshot;
}

Future<RawSnapshotLoad> loadStoredRawSnapshot(
  String id, {
  Map<String, Object?> fields = const {},
}) async {
  final Map<String, Object?>? raw;
  try {
    raw = await LocalDbService.getDetailRaw(id);
  } catch (_) {
    return const RawSnapshotLoad(RawSnapshotState.unavailable);
  }
  if (raw == null) return const RawSnapshotLoad(RawSnapshotState.missing);
  final List<int> bytes;
  try {
    bytes = stored.decompressAndVerifyRawDetail(
      Uint8List.fromList((raw['raw_zlib'] as List).cast<int>()),
      raw['raw_sha256'] as String,
    );
    if (bytes.length != raw['raw_size']) {
      return const RawSnapshotLoad(RawSnapshotState.corrupt);
    }
  } catch (_) {
    return const RawSnapshotLoad(RawSnapshotState.corrupt);
  }
  try {
    final base = await LocalDbService.readReparseBase(id);
    return RawSnapshotLoad(
      RawSnapshotState.ready,
      rawSnapshot(
        utf8.decode(bytes),
        raw['fetched_at'] as String,
        raw['source'] as String,
        {...?base, ...fields},
      ),
    );
  } on FormatException {
    return const RawSnapshotLoad(RawSnapshotState.unsupported);
  } catch (_) {
    return const RawSnapshotLoad(RawSnapshotState.unavailable);
  }
}

Future<Map<String, Object?>?> rawForAdapter(
  String id,
  Map<String, Object?> adapter,
) {
  final fields = <String, Object?>{
    ...?((adapter['_raw_fields'] as Map?)?.cast<String, Object?>()),
  };
  if (adapter['photo_first_capture'] != null) {
    fields['사진_첫촬영'] = adapter['photo_first_capture'];
  }
  if (adapter['photo_last_capture'] != null) {
    fields['사진_끝촬영'] = adapter['photo_last_capture'];
  }
  return storedRawSnapshot(id, fields: fields);
}

/// True when the cached central status says v2 is accepted. Local read only.
Future<bool> rawModeReady(CommunityStore? store) async {
  if (store == null) return false;
  try {
    final text = await store.meta('ingest_status');
    return text != null &&
        rawV2Ready((jsonDecode(text) as Map).cast<String, Object?>());
  } catch (_) {
    return false;
  }
}

/// Preserve the exact freshly prepared body independently of cached server
/// capability. This grants no sharing authority. A preparation failure returns
/// null; the draft stays raw_required/retry, never an old-body/v1 success.
Future<Map<String, Object?>?> rawSnapshotIfReady(
  CommunityStore? store,
  stored.RawDetailUpsert? detail,
  Map<String, Object?> fields,
) async {
  if (detail == null) return null;
  try {
    return rawSnapshot(
      utf8.decode(
        stored.decompressAndVerifyRawDetail(detail.zlib, detail.sha256),
      ),
      detail.fetchedAt,
      detail.source,
      fields,
    );
  } catch (_) {
    return null;
  }
}
