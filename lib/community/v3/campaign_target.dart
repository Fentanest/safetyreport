import 'dart:convert';
import 'package:crypto/crypto.dart' show sha256;
import 'persistence.dart';
import 'metadata.dart';
import 'wire.dart';

Map<String, Object?> _fields(Map source, List<String> keys) => {
  for (final key in keys)
    if (source.containsKey(key) &&
        (source[key] == null ||
            source[key] is String ||
            source[key] is num ||
            source[key] is bool))
      key: source[key],
};
Map<String, Object?> _descriptor(Map source) => {
  ..._fields(source, [
    'storage_scope',
    'account_id',
    'dataset_key',
    'purpose',
    'campaign_generation',
    'attempt_seq',
    'manifest_version',
    'run_id',
    'source_report_id',
    'source_report_key',
    'source_revision',
    'raw_sha256',
    'supplement_sha256',
  ]),
  if (source['binding'] is Map)
    'binding': compactV3Binding(source['binding'] as Map),
};
Map<String, Object?> _linkMetadata(Map source) => {
  ..._fields(source, [
    'version',
    'event_id',
    'event_ref',
    'phase',
    'request_ref',
    'request_id',
    'request_digest',
  ]),
  if (source['target'] is Map) 'target': _descriptor(source['target'] as Map),
  if (source['origin'] is Map) 'origin': _descriptor(source['origin'] as Map),
};

/// I10: immutable manifest target address, distinct from content equality.
class V3CampaignTarget {
  V3CampaignTarget(this.slot, this.content);
  final Map<String, Object?> slot, content;
  Map<String, Object?> get descriptor => {...slot, ...content};
  String get key => 'campaign_target:${v3Hash(slot)}';
  String get source => slot['source_report_id'] as String;
  int get revision => slot['source_revision'] as int;
  int get attemptSeq => (slot['attempt_seq'] as int?) ?? 1;
  String get headNamespace =>
      campaignHeadNamespace(slot['campaign_generation'], attemptSeq);

  bool matchesEvent(Map event) =>
      event['source_report_id'] == source &&
      event['source_revision'] == revision &&
      event['raw'] is Map &&
      (event['raw'] as Map)['sha256'] == content['raw_sha256'] &&
      event['supplement_sha256'] == content['supplement_sha256'];
  bool sameAddress(Map origin, Map event) =>
      origin['purpose'] == 'campaign' &&
      origin['campaign_generation'] == slot['campaign_generation'] &&
      origin['manifest_version'] == slot['manifest_version'] &&
      origin['run_id'] == slot['run_id'] &&
      event['source_report_id'] == source &&
      event['source_revision'] == revision;
  bool matchesOrigin(Map origin, Map event) {
    if (!sameAddress(origin, event) ||
        !matchesEvent(event) ||
        origin['dataset_key'] != slot['dataset_key']) {
      return false;
    }
    if (origin['account_id'] is! String) return false;
    if (slot['account_id'] != null &&
        origin['account_id'] != slot['account_id']) {
      return false;
    }
    final binding = slot['binding'];
    final actual = origin['binding'] is Map ? origin['binding'] as Map : origin;
    if (actual['connection_id'] is! String ||
        actual['consent_grant_id'] is! String ||
        actual['writer_epoch'] is! int) {
      return false;
    }
    return binding is! Map ||
        binding.keys.every((key) => actual[key] == binding[key]);
  }
}

bool _fullEventValid(Map event) {
  final raw = event['raw'];
  if (raw is! Map || raw['body'] is! String || raw['size'] is! int) {
    return false;
  }
  final bytes = utf8.encode(raw['body'] as String);
  return bytes.length == raw['size'] &&
      sha256.convert(bytes).toString() == raw['sha256'];
}

Map<String, Object?>? _single(Map body) {
  final events = body['events'];
  return events is List && events.length == 1 && events.single is Map
      ? (events.single as Map).cast<String, Object?>()
      : null;
}

bool knownCampaignTracking(Map tracking, V3CampaignTarget target) {
  final event = tracking['event'],
      ack = tracking['ack'],
      digest = tracking['request_digest'];
  if (event is! Map ||
      ack is! Map ||
      digest is! String ||
      !target.matchesOrigin(tracking, event)) {
    return false;
  }
  try {
    // challenge is deliberately absent from compact handoff. This is a local
    // correlation check, never a fabricated replacement for the full ACK.
    validateV3Ack(
      {...ack.cast<String, Object?>(), 'challenge': null},
      {
        'request_id': tracking['request_id'],
        'events': [event],
      },
      digest,
    );
    return true;
  } catch (_) {
    return false;
  }
}

/// A single instance is a scoped run snapshot. Legacy adoption is permitted
/// only by complete origin + revision/content evidence and a unique event ID.
class V3CampaignTargets {
  V3CampaignTargets({
    required this.state,
    required this.run,
    required this.dataset,
    required this.account,
    required this.binding,
    required this.generation,
    required this.manifest,
    required this.revisions,
    this.attemptSeq = 1,
  });
  final int attemptSeq;
  final V3State state;
  final String run, dataset;
  final String? account, manifest;
  final Map<String, Object?>? binding;
  final Object? generation;
  final Map<String, int>? revisions;
  final Set<String> blockedEvents = {};
  final Set<String> _blocked = {};
  final Map<String, V3CampaignTarget> _targets = {};

  V3CampaignTarget? target(Map<String, Object?> input) {
    final source = input['source_report_id'],
        raw = input['raw'],
        revision = revisions?[source];
    if (source is! String ||
        raw is! Map ||
        raw['sha256'] is! String ||
        input['supplement_sha256'] is! String ||
        revision == null ||
        revision < 1 ||
        generation is! int ||
        (generation as int) < 1 ||
        manifest == null ||
        manifest!.isEmpty ||
        run.isEmpty) {
      return null;
    }
    return V3CampaignTarget(
      {
        'storage_scope': state is SqlV3State
            ? (state as SqlV3State).scope
            : null,
        'account_id': account,
        'dataset_key': dataset,
        'binding': binding == null ? null : compactV3Binding(binding!),
        'purpose': 'campaign',
        'campaign_generation': generation,
        if (attemptSeq > 1) 'attempt_seq': attemptSeq,
        'manifest_version': manifest,
        'run_id': run,
        'source_report_id': source,
        'source_report_key': v3SourceKey(source),
        'source_revision': revision,
      },
      {
        'raw_sha256': raw['sha256'],
        'supplement_sha256': input['supplement_sha256'],
      },
    );
  }

  Future<void> prepare(List<Map<String, Object?>> inputs) async {
    for (final input in inputs) {
      final t = target(input);
      if (t == null) continue;
      final previous = _targets[t.key];
      if (previous != null &&
          v3Hash(previous.descriptor) != v3Hash(t.descriptor)) {
        _blocked.add(t.key);
      }
      _targets[t.key] = t;
    }
    final batches = await state.entries('batch:');
    final tracks = await state.entries('tracking:');
    final renewals = await state.entries('renewal:');
    for (final t in _targets.values) {
      final candidates =
          <
            String,
            ({
              Map<String, Object?> origin,
              Map<String, Object?> event,
              bool tracking,
              bool renewal,
            })
          >{};
      final related = <String>{};
      for (final entry in batches.entries) {
        final event = _single(entry.value);
        if (event == null || !t.sameAddress(entry.value, event)) continue;
        final id = entry.key.substring('batch:'.length);
        related.add(id);
        if (event['event_id'] != id ||
            !_fullEventValid(event) ||
            !t.matchesOrigin(entry.value, event)) {
          _blocked.add(t.key);
          continue;
        }
        candidates[id] = (
          origin: entry.value,
          event: event,
          tracking: false,
          renewal: false,
        );
      }
      for (final entry in tracks.entries) {
        final event = entry.value['event'];
        if (event is! Map || !t.sameAddress(entry.value, event)) continue;
        final id = entry.key.substring('tracking:'.length);
        related.add(id);
        if (event['event_id'] != id || !knownCampaignTracking(entry.value, t)) {
          _blocked.add(t.key);
          continue;
        }
        candidates[id] = (
          origin: entry.value,
          event: event.cast<String, Object?>(),
          tracking: true,
          renewal: false,
        );
      }
      for (final entry in renewals.entries) {
        final body = entry.value['body'];
        if (body is! Map) continue;
        final event = _single(body);
        if (event == null || !t.sameAddress(body, event)) continue;
        final id = entry.key.substring('renewal:'.length);
        related.add(id);
        if (event['event_id'] != id || !t.matchesOrigin(body, event)) {
          _blocked.add(t.key);
          continue;
        }
        candidates.putIfAbsent(
          id,
          () => (
            origin: body.cast<String, Object?>(),
            event: event,
            tracking: false,
            renewal: true,
          ),
        );
      }
      final link = await state.read(t.key);
      if (link != null) {
        final id = link['event_id'];
        if (id is String) related.add(id);
        if (link['version'] != 1 ||
            id is! String ||
            ![
              'prepared',
              'signed',
              'renewal',
              'delivered',
            ].contains(link['phase']) ||
            link['target'] is! Map ||
            v3Hash(link['target']) != v3Hash(t.descriptor)) {
          _blocked.add(t.key);
        } else if (candidates.keys.any((candidate) => candidate != id)) {
          _blocked.add(t.key);
        }
      }
      if (link?['request_ref'] is String) {
        final archived = await state.read(link!['request_ref'] as String);
        final active = await state.read('batch:${link['event_id']}');
        if (archived != null &&
            active != null &&
            v3Hash(archived) != v3Hash(active)) {
          _blocked.add(t.key);
        }
      }
      if (candidates.length > 1) _blocked.add(t.key);
      if (_blocked.contains(t.key)) {
        blockedEvents.addAll(related);
        continue;
      }
      if (link == null && candidates.length == 1) {
        final id = candidates.keys.single, c = candidates.values.single;
        await v3Atomic(state, (tx) async {
          if (await tx.read(t.key) != null) return;
          await _bind(
            tx,
            t,
            id,
            c.event,
            phase: c.tracking
                ? 'delivered'
                : c.renewal
                ? 'renewal'
                : 'prepared',
          );
          if (!c.tracking) {
            await recordCampaignRequest(tx, c.origin);
            if (c.renewal) {
              final saved = (await tx.read(t.key))!;
              await writeV3Metadata(tx, t.key, {
                ..._linkMetadata(saved),
                'phase': 'renewal',
              });
            }
          }
        });
      }
    }
  }

  Future<void> _bind(
    V3State tx,
    V3CampaignTarget t,
    String id,
    Map<String, Object?> event, {
    String phase = 'prepared',
  }) async {
    final payload = 'campaign_event:$id';
    if (await tx.read(payload) == null &&
        event['raw'] is Map &&
        (event['raw'] as Map)['body'] is String) {
      await tx.write(payload, event);
    }
    await writeV3Metadata(tx, t.key, {
      'version': 1,
      'target': t.descriptor,
      'event_id': id,
      'event_ref': payload,
      'phase': phase,
    });
    await writeV3Metadata(tx, 'campaign_target_for:$id', {'target_key': t.key});
  }

  Future<Map<String, Object?>?> select(
    Map<String, Object?> input,
    Future<Map<String, Object?>> Function(V3State tx, V3CampaignTarget target)
    create,
  ) async {
    final t = target(input);
    if (t == null || _blocked.contains(t.key)) return null;
    return v3Atomic<Map<String, Object?>?>(state, (tx) async {
      final link = await tx.read(t.key);
      if (link != null) {
        if (link['target'] is! Map ||
            v3Hash(link['target']) != v3Hash(t.descriptor)) {
          return null;
        }
        final id = link['event_id'];
        if (id is! String || await v3IsInactive(tx, id)) return null;
        final tracking = await tx.read('tracking:$id');
        if (tracking != null && knownCampaignTracking(tracking, t)) {
          return (tracking['event'] as Map).cast<String, Object?>();
        }
        if (link['phase'] == 'delivered' && await tx.read('ack:$id') == null) {
          return null;
        }
        final renewal = await tx.read('renewal:$id');
        final renewalBody = renewal?['body'];
        final canRenew =
            renewalBody is Map &&
            renewalBody['request_id'] == link['request_id'] &&
            _single(renewalBody) != null &&
            t.matchesOrigin(renewalBody, _single(renewalBody)!);
        final body =
            await tx.read('batch:$id') ??
            (link['request_ref'] is String
                ? await tx.read(link['request_ref'] as String)
                : null);
        if (body != null && !canRenew) {
          final e = _single(body);
          if (e == null ||
              e['event_id'] != id ||
              !t.matchesOrigin(body, e) ||
              body['request_id'] != link['request_id'] ||
              v3HashForRequest(body) != link['request_digest']) {
            return null;
          }
          if (await tx.read('batch:$id') == null) {
            await tx.write('batch:$id', body);
          }
          return e;
        }
        if (link['phase'] != 'prepared' && !canRenew) return null;
        final eventRef = link['event_ref'];
        if (eventRef is! String) return null;
        final event = await tx.read(eventRef);
        return event != null &&
                event['event_id'] == id &&
                _fullEventValid(event) &&
                t.matchesEvent(event)
            ? event
            : null;
      }
      // A surviving head may be an unclaimed pre-HTTP checkpoint, but an ACK
      // without origin, a previous target claim, or headless observation is NOT
      // proof of a new intent. Ambiguity never falls through to event().
      final head = await tx.read('head:${t.headNamespace}${t.source}');
      final e = head?['event'];
      if (e is Map && e['event_id'] is String) {
        final id = e['event_id'] as String;
        if (await tx.read('campaign_target_for:$id') != null ||
            await tx.read('ack:$id') != null ||
            await tx.read('tracking:$id') != null ||
            !t.matchesEvent(e)) {
          return null;
        }
      } else {
        for (final birth in (await tx.entries('observation:')).values) {
          if (birth['source_report_id'] == t.source &&
              birth['source_revision'] == t.revision &&
              birth['campaign_generation'] == generation) {
            return null;
          }
        }
      }
      final chosen = await create(tx, t);
      await _bind(tx, t, chosen['event_id'] as String, chosen);
      return chosen;
    });
  }
}

/// I10b: immutable canonical payload + reference/phase are committed with the
/// active batch, before HTTP. Only an explicit matching renewal replaces it.
Future<void> recordCampaignRequest(
  V3State tx,
  Map<String, Object?> body,
) async {
  if (body['purpose'] != 'campaign') return;
  final event = _single(body);
  if (event == null) return;
  final id = event['event_id'];
  final reverse = await tx.read('campaign_target_for:$id');
  final key = reverse?['target_key'];
  if (key is! String) return;
  final link = await tx.read(key);
  if (link == null || link['event_id'] != id) return;
  final descriptor = link['target'] as Map;
  final t = V3CampaignTarget(
    Map<String, Object?>.from(descriptor)
      ..remove('raw_sha256')
      ..remove('supplement_sha256'),
    {
      'raw_sha256': descriptor['raw_sha256'],
      'supplement_sha256': descriptor['supplement_sha256'],
    },
  );
  if (!t.matchesOrigin(body, event)) throw const V3StorageWait();
  final renewal = (await tx.read('renewal:$id'))?['body'];
  if (link['request_id'] != null &&
      link['request_id'] != body['request_id'] &&
      !(renewal is Map && renewal['request_id'] == link['request_id'])) {
    throw const V3StorageWait();
  }
  final ref = 'campaign_request:$id:${body['request_id']}';
  final old = await tx.read(ref);
  if (old != null && v3Hash(old) != v3Hash(body)) throw const V3StorageWait();
  if (old == null) await tx.write(ref, body);
  await writeV3Metadata(tx, key, {
    ..._linkMetadata(link),
    'origin': {
      ..._fields(body, [
        'account_id',
        'dataset_key',
        'purpose',
        'campaign_generation',
        'manifest_version',
        'run_id',
      ]),
      'binding': compactV3Binding(body),
      'source_report_id': event['source_report_id'],
      'source_revision': event['source_revision'],
      'raw_sha256': (event['raw'] as Map)['sha256'],
      'supplement_sha256': event['supplement_sha256'],
    },
    'phase': 'signed',
    'request_ref': ref,
    'request_id': body['request_id'],
    'request_digest': v3HashForRequest(body),
  });
}

Future<void> recordCampaignDelivery(V3State tx, String id) async {
  final key = (await tx.read('campaign_target_for:$id'))?['target_key'];
  if (key is! String) return;
  final link = await tx.read(key);
  if (link != null && link['event_id'] == id) {
    await writeV3Metadata(tx, key, {
      ..._linkMetadata(link),
      'phase': 'delivered',
    });
  }
}
