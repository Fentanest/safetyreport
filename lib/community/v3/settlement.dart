import 'dart:collection';
import 'metadata.dart';
import 'persistence.dart';
import 'wire.dart';

/// A queue UUID is a locator, never evidence of a new observation.
class V3QueueObservation {
  const V3QueueObservation({
    required this.scope,
    required this.itemId,
    required this.identity,
    required this.sourceId,
    required this.state,
  });
  final String scope, itemId, identity, sourceId, state;
  Map<String, Object?> toJson() => {
    'scope': scope,
    'item_id': itemId,
    'identity': identity,
    'source_id': sourceId,
    'state': state,
  };
  factory V3QueueObservation.fromJson(Map value) => V3QueueObservation(
    scope: value['scope'] as String,
    itemId: value['item_id'] as String,
    identity: value['identity'] as String,
    sourceId: value['source_id'] as String,
    state: value['state'] as String,
  );
  bool matches(Map<String, Object?> input) =>
      state == 'ready' &&
      sourceId == input['source_report_id'] &&
      identity ==
          v3Hash({
            'source_report_id': sourceId,
            'state': 'ready',
            'raw_sha256': (input['raw'] as Map?)?['sha256'],
            'supplement_sha256': input['supplement_sha256'],
          });
}

class V3Settlement {
  const V3Settlement({
    required this.observation,
    required this.eventId,
    required this.kind,
    required this.reference,
  });
  final V3QueueObservation observation;
  final String eventId, kind, reference;
  String get scope => observation.scope;
  String get itemId => observation.itemId;
  String get identity => observation.identity;
  bool get durable =>
      kind == 'delivered' ||
      kind == 'serverSuperseded' ||
      kind == 'quarantinedDurable' ||
      kind == 'finalNonDelivery';
  Map<String, Object?> toJson() => {
    ...observation.toJson(),
    'event_id': eventId,
    'kind': kind,
    'reference': reference,
  };
  factory V3Settlement.fromJson(Map value) => V3Settlement(
    observation: V3QueueObservation.fromJson(value),
    eventId: value['event_id'] as String,
    kind: value['kind'] as String,
    reference: value['reference'] as String,
  );
}

Future<bool> matchesV3ServerSupersededSettlement(
  V3State state,
  V3Settlement settlement,
) async {
  final id = settlement.eventId;
  if (settlement.reference != 'tracking:$id') return false;
  final tracking = await validatedV3ServerSuperseded(state, id);
  if (tracking == null ||
      !settlement.observation.matches(
        (tracking['event'] as Map).cast<String, Object?>(),
      )) {
    return false;
  }
  final link = await state.read(
    'intent_item:${v3Hash(settlement.scope)}:${settlement.itemId}',
  );
  if (link?['event_id'] != id ||
      link?['scope'] != settlement.scope ||
      link?['item_id'] != settlement.itemId ||
      link?['source_id'] != settlement.observation.sourceId ||
      link?['identity'] != settlement.identity ||
      link?['source_revision'] !=
          (tracking['event'] as Map)['source_revision']) {
    return false;
  }
  final handoff = await state.read(
    'handoff:$id:${v3Hash(settlement.scope)}:${settlement.itemId}',
  );
  return handoff != null && v3Hash(handoff) == v3Hash(settlement.toJson());
}

/// Counters remain map-compatible; callers acknowledge only durable identities.
class V3UploadResult extends MapBase<String, int> {
  final Map<String, int> counts = {
    'sent': 0,
    'acked': 0,
    'superseded': 0,
    'waiting': 0,
    'published': 0,
    'not_public': 0,
    'blocked': 0,
    'quarantined': 0,
  };
  final List<V3Settlement> settlements = [];
  final Set<String> completedEvents = {};
  final Map<String, String> unsettled = {};
  @override
  int? operator [](Object? key) => counts[key];
  @override
  void operator []=(String key, int value) => counts[key] = value;
  @override
  Iterable<String> get keys => counts.keys;
  @override
  void clear() => counts.clear();
  @override
  int? remove(Object? key) => counts.remove(key);
}
