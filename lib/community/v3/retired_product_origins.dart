import 'persistence.dart';

/// Read-only tombstones for old product origins. This is not upload authority:
/// normal scope/body/ACK, inactive guards and ownership egress still authorize
/// every request. No target is adopted, repaired, selected, or rewritten here.
class RetiredProductOrigins {
  RetiredProductOrigins._(this.ids);
  final Set<String> ids;
  bool allows(String id) => !ids.contains(id);
  static bool productEvent(Map event) =>
      (event['metadata'] is Map &&
          (event['metadata'] as Map)['collection_purpose'] == 'campaign') ||
      (event['head_namespace'] is String &&
          (event['head_namespace'] as String).startsWith('campaign:'));

  static Future<RetiredProductOrigins> read(V3State state) async {
    final ids = <String>{};
    if (state is SqlBacked) {
      // Only IDs leave SQLite; normal raw head/payload JSON is never loaded
      // into Dart to enumerate a removed product's old addresses.
      final rows = await (state as SqlBacked).executor.rawQuery(
        '''SELECT CASE
        WHEN key GLOB 'campaign_target_for:*' THEN substr(key,21)
        WHEN key GLOB 'campaign_target:*' THEN json_extract(value,'\$.event_id')
        WHEN key GLOB 'head:campaign:*' THEN json_extract(value,'\$.event.event_id')
        WHEN key GLOB 'tracking:*' THEN substr(key,10)
        WHEN key GLOB 'batch:*' THEN substr(key,7)
        WHEN key GLOB 'renewal:*' THEN substr(key,9)
        ELSE substr(key,9) END event_id
        FROM (SELECT key,CASE WHEN json_valid(value) THEN value ELSE '{}' END value FROM v3_client_state WHERE scope=?) WHERE (
          key GLOB 'campaign_target_for:*' OR key GLOB 'campaign_target:*'
          OR key GLOB 'head:campaign:*'
          OR (key GLOB 'batch:*' AND (json_extract(value,'\$.purpose')='campaign' OR json_extract(value,'\$.campaign_generation') IS NOT NULL OR json_extract(value,'\$.manifest_version') IS NOT NULL))
          OR (key GLOB 'renewal:*' AND (json_extract(value,'\$.body.purpose')='campaign' OR json_extract(value,'\$.body.campaign_generation') IS NOT NULL OR json_extract(value,'\$.body.manifest_version') IS NOT NULL))
          OR (key GLOB 'tracking:*' AND (json_extract(value,'\$.purpose')='campaign'
            OR json_extract(value,'\$.campaign_generation') IS NOT NULL
            OR json_extract(value,'\$.manifest_version') IS NOT NULL))
          OR (key GLOB 'receipt:*' AND json_extract(value,'\$._head_namespace') LIKE 'campaign:%'))''',
        [(state as SqlBacked).stateScope],
      );
      for (final row in rows) {
        if (row['event_id'] is String) ids.add(row['event_id'] as String);
      }
    } else {
      // Same inspection contract for non-SQL stores; no authorization fallback.
      for (final key in (await state.entries('campaign_target_for:')).keys) {
        ids.add(key.substring(20));
      }
      for (final row in (await state.entries('campaign_target:')).values) {
        if (row['event_id'] is String) ids.add(row['event_id'] as String);
      }
      for (final row in (await state.entries('head:campaign:')).values) {
        final event = row['event'];
        if (event is Map && event['event_id'] is String) {
          ids.add(event['event_id'] as String);
        }
      }
      for (final entry in (await state.entries('tracking:')).entries) {
        if (entry.value['purpose'] == 'campaign' ||
            entry.value['campaign_generation'] != null ||
            entry.value['manifest_version'] != null) {
          ids.add(entry.key.substring(9));
        }
      }
      for (final prefix in ['batch:', 'renewal:']) {
        await for (final entry in v3Entries(state, prefix)) {
          final body = prefix == 'batch:'
              ? entry.value
              : (entry.value['body'] as Map?)?.cast<String, Object?>();
          if (body != null &&
              (body['purpose'] == 'campaign' ||
                  body['campaign_generation'] != null ||
                  body['manifest_version'] != null)) {
            ids.add(entry.key.substring(prefix.length));
          }
        }
      }
      for (final entry in (await state.entries('receipt:')).entries) {
        if (entry.value['_head_namespace'] is String &&
            (entry.value['_head_namespace'] as String).startsWith(
              'campaign:',
            )) {
          ids.add(entry.key.substring(8));
        }
      }
    }
    return RetiredProductOrigins._(ids);
  }
}
