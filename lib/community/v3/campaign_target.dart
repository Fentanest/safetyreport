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
// Legacy optional binding was omitted from metadata when unknown. Preserve
// that representation while comparing it with the explicit-null selector slot.
String _descriptorHash(Map source) {
  final normalized = Map<Object?, Object?>.from(source);
  if (normalized['binding'] == null) normalized.remove('binding');
  return v3Hash(normalized);
}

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
  final Set<String> _allowedEvents = {};
  final Set<String> _storedEvents = {};
  final Set<String> _normalEvents = {};
  final Set<String> _campaignEvents = {};
  final Set<String> _deniedEvents = {};

  // I10f: absence from a deny set is never evidence of authorization.
  bool allowsEvent(String id) => _allowedEvents.contains(id);
  bool isCampaignEvent(String id) => _campaignEvents.contains(id);
  bool allowsOutsideCampaign(String id) =>
      _normalEvents.contains(id) || allowsEvent(id);
  final Set<String> _blocked = {};
  final Map<String, V3CampaignTarget> _targets = {};
  final Map<String, String> _linkKeys = {};

  bool _matchesStoredDescriptor(Map descriptor, V3CampaignTarget t) {
    final value = Map<Object?, Object?>.from(descriptor);
    // A transparent legacy V3State wrapper could hide the physical SQL scope.
    // The scoped row lookup supplies it; a known contrary scope is never changed.
    if (value.containsKey('storage_scope') && value['storage_scope'] == null) {
      value['storage_scope'] = t.slot['storage_scope'];
    }
    if (value.containsKey('account_id') && value['account_id'] == null) {
      value['account_id'] = t.slot['account_id'];
    }
    if (value['binding'] == null) value['binding'] = t.slot['binding'];
    return _descriptorHash(value) == _descriptorHash(t.descriptor);
  }

  V3CampaignTarget? target(Map<String, Object?> input) => _target(
    input,
    revisions?[input['source_report_id']],
    generation,
    manifest,
    run,
  );

  V3CampaignTarget? _target(
    Map input,
    Object? revision,
    Object? generation,
    Object? manifest,
    Object? run, {
    Map? identity,
  }) {
    final source = input['source_report_id'], raw = input['raw'];
    if (source is! String ||
        raw is! Map ||
        raw['sha256'] is! String ||
        input['supplement_sha256'] is! String ||
        revision is! int ||
        revision < 1 ||
        generation is! int ||
        generation < 1 ||
        manifest is! String ||
        manifest.isEmpty ||
        run is! String ||
        run.isEmpty) {
      return null;
    }
    return V3CampaignTarget(
      {
        'storage_scope': state is SqlV3State
            ? (state as SqlV3State).scope
            : null,
        'account_id': identity == null ? account : identity['account_id'],
        'dataset_key': dataset,
        'binding': identity == null
            ? (binding == null ? null : compactV3Binding(binding!))
            : (identity['binding'] is Map
                  ? compactV3Binding(identity['binding'] as Map)
                  : identity['connection_id'] is String
                  ? compactV3Binding(identity)
                  : null),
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

  V3CampaignTarget? _storedTarget(Map origin, Map event) =>
      origin['purpose'] == 'campaign'
      ? _target(
          event,
          event['source_revision'],
          origin['campaign_generation'],
          origin['manifest_version'],
          origin['run_id'],
          identity: origin,
        )
      : null;

  void _addTarget(V3CampaignTarget t) {
    final previous = _targets[t.key];
    if (previous != null &&
        _descriptorHash(previous.descriptor) != _descriptorHash(t.descriptor)) {
      _blocked.add(t.key);
    }
    _targets[t.key] = t;
  }

  Future<void> prepare(List<Map<String, Object?>> inputs) async {
    _allowedEvents.clear();
    _storedEvents.clear();
    _normalEvents.clear();
    _campaignEvents.clear();
    _deniedEvents.clear();
    _blocked.clear();
    _targets.clear();
    _linkKeys.clear();
    for (final input in inputs) {
      final t = target(input);
      if (t != null) _addTarget(t);
    }
    final batches = await state.entries('batch:');
    final tracks = await state.entries('tracking:');
    final renewals = await state.entries('renewal:');
    final links = await state.entries('campaign_target:');
    final claims = <String, Set<String>>{};
    final origins = <String, Set<String>>{};
    final malformed = <String>{};
    final uncertain = <({Map? origin, Map? event})>[];
    void discover(String id, Map? origin, Map? event) {
      _storedEvents.add(id);
      final isCampaign =
          origin?['purpose'] == 'campaign' ||
          origin?['campaign_generation'] != null ||
          origin?['manifest_version'] != null ||
          (origin?['head_namespace'] is String &&
              (origin!['head_namespace'] as String).startsWith('campaign:')) ||
          (event?['metadata'] is Map &&
              (event!['metadata'] as Map)['collection_purpose'] == 'campaign');
      if (!isCampaign) {
        _normalEvents.add(id);
        return;
      }
      _campaignEvents.add(id);
      if (origin != null &&
          account != null &&
          origin['account_id'] != account) {
        malformed.add(id);
      }
      if (origin != null && event != null) {
        final b = origin['binding'] is Map ? origin['binding'] as Map : origin;
        if (origin['account_id'] is String &&
            b['connection_id'] is String &&
            b['consent_grant_id'] is String &&
            b['writer_epoch'] is int) {
          (origins[id] ??= {}).add(
            v3Hash({
              ..._fields(origin, [
                'account_id',
                'dataset_key',
                'purpose',
                'campaign_generation',
                'manifest_version',
                'run_id',
              ]),
              'binding': compactV3Binding(b),
              'source_report_id': event['source_report_id'],
              'source_revision': event['source_revision'],
              'raw_sha256': event['raw'] is Map
                  ? (event['raw'] as Map)['sha256']
                  : null,
              'supplement_sha256': event['supplement_sha256'],
            }),
          );
        }
      }
      final t = origin == null || event == null
          ? null
          : _storedTarget(origin, event);
      if (t == null) {
        malformed.add(id);
        uncertain.add((origin: origin, event: event));
      } else {
        _addTarget(t);
        (claims[id] ??= {}).add(t.key);
      }
    }

    for (final entry in batches.entries) {
      discover(
        entry.key.substring('batch:'.length),
        entry.value,
        _single(entry.value),
      );
    }
    for (final entry in renewals.entries) {
      final body = entry.value['body'];
      discover(
        entry.key.substring('renewal:'.length),
        body is Map ? body : null,
        body is Map ? _single(body) : null,
      );
    }
    for (final entry in tracks.entries) {
      final event = entry.value['event'];
      discover(
        entry.key.substring('tracking:'.length),
        entry.value,
        event is Map ? event : null,
      );
    }
    for (final entry in links.entries) {
      final descriptor = entry.value['target'], id = entry.value['event_id'];
      // Canonical and tracking origins complete legacy optional identity slots;
      // this is event/request correlation, never content-only inference.
      final ref = entry.value['request_ref'];
      final archived = ref is String ? await state.read(ref) : null;
      if (id is String && archived != null) {
        discover(id, archived, _single(archived));
      }
      final event = descriptor is Map
          ? {
              'source_report_id': descriptor['source_report_id'],
              'source_revision': descriptor['source_revision'],
              'raw': {'sha256': descriptor['raw_sha256']},
              'supplement_sha256': descriptor['supplement_sha256'],
            }
          : null;
      final originKeys = id is String ? claims[id] : null;
      final t = originKeys?.length == 1
          ? _targets[originKeys!.single]
          : descriptor is Map
          ? _storedTarget(descriptor, event!)
          : null;
      if (id is! String) {
        if (t != null) {
          _addTarget(t);
          _blocked.add(t.key);
        } else {
          uncertain.add((
            origin: descriptor is Map ? descriptor : null,
            event: event,
          ));
        }
        continue;
      }
      _storedEvents.add(id);
      _campaignEvents.add(id);
      final originalSlot = descriptor is Map
          ? (Map<Object?, Object?>.from(descriptor)
              ..remove('raw_sha256')
              ..remove('supplement_sha256')
              ..putIfAbsent('binding', () => null))
          : null;
      final originalKey = originalSlot == null
          ? null
          : 'campaign_target:${v3Hash(originalSlot)}';
      if (t == null ||
          originalKey != entry.key ||
          !_matchesStoredDescriptor(descriptor as Map, t) ||
          (_linkKeys.containsKey(t.key) && _linkKeys[t.key] != entry.key)) {
        malformed.add(id);
        uncertain.add((
          origin: descriptor is Map ? descriptor : null,
          event: event,
        ));
      } else {
        _addTarget(t);
        _linkKeys[t.key] = entry.key;
        (claims[id] ??= {}).add(t.key);
      }
    }
    // A partial origin cannot be used to infer a fresh intent. Known contrary
    // address fields separate targets; missing fields leave them unresolved.
    for (final t in _targets.values) {
      for (final u in uncertain) {
        final source = u.event?['source_report_id'];
        final revision = u.event?['source_revision'];
        if (source is String && source != t.source) continue;
        if (revision is int && revision > 0 && revision != t.revision) continue;
        bool contrary(String key) {
          final value = u.origin?[key];
          final known = key == 'campaign_generation'
              ? value is int && value > 0
              : value is String && value.isNotEmpty;
          return known && value != t.slot[key];
        }

        if ([
          'campaign_generation',
          'manifest_version',
          'run_id',
        ].any(contrary)) {
          continue;
        }
        _blocked.add(t.key);
      }
    }
    // Bare receipt/head evidence cannot authorize a campaign request. Register
    // it so a normal uploader also denies it until full origin is established.
    for (final entry in (await state.entries('receipt:')).entries) {
      final ns = entry.value['_head_namespace'];
      if (ns is String) {
        final id = entry.key.substring('receipt:'.length);
        (ns.startsWith('campaign:') ? _campaignEvents : _normalEvents).add(id);
      }
    }
    for (final entry in (await state.entries('head:')).entries) {
      final event = entry.value['event'];
      if (event is Map && event['event_id'] is String) {
        (entry.key.startsWith('head:campaign:')
                ? _campaignEvents
                : _normalEvents)
            .add(event['event_id'] as String);
      }
    }
    for (final entry in claims.entries) {
      if (entry.value.length > 1 ||
          (origins[entry.key]?.length ?? 0) > 1 ||
          malformed.contains(entry.key)) {
        _blocked.addAll(entry.value);
        _deniedEvents.add(entry.key);
      }
    }
    _deniedEvents.addAll(malformed);
    final approved = <String>{};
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
        if (event['event_id'] != id ||
            !_fullEventValid(event) ||
            !t.matchesOrigin(body, event)) {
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
      final linkKey = _linkKeys[t.key] ?? t.key;
      final link = await state.read(linkKey);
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
            !_matchesStoredDescriptor(link['target'] as Map, t)) {
          _blocked.add(t.key);
        } else if (candidates.keys.any((candidate) => candidate != id)) {
          _blocked.add(t.key);
        }
      }
      final archived = link?['request_ref'] is String
          ? await state.read(link!['request_ref'] as String)
          : null;
      final archivedEvent = archived == null ? null : _single(archived);
      final archiveValid =
          link != null &&
          archived != null &&
          archivedEvent != null &&
          archivedEvent['event_id'] == link['event_id'] &&
          _fullEventValid(archivedEvent) &&
          t.matchesOrigin(archived, archivedEvent) &&
          archived['request_id'] == link['request_id'] &&
          v3HashForRequest(archived) == link['request_digest'];
      if (link != null) {
        final id = link['event_id'];
        final active = id is String ? batches['batch:$id'] : null;
        if (archived != null &&
            (!archiveValid ||
                (active != null && v3Hash(archived) != v3Hash(active)))) {
          _blocked.add(t.key);
        }
        if (candidates.length == 1 && link['request_id'] != null) {
          final c = candidates.values.single;
          final sameRequest =
              c.origin['request_id'] == link['request_id'] &&
              (c.tracking
                      ? c.origin['request_digest']
                      : v3HashForRequest(c.origin)) ==
                  link['request_digest'];
          // A stale predecessor renewal cannot replace an already-signed newer
          // canonical request. The exact newer request is restored below.
          if (!sameRequest &&
              !(c.renewal &&
                  archiveValid &&
                  v3Hash(c.event) == v3Hash(archivedEvent))) {
            _blocked.add(t.key);
          }
        }
      }
      if (candidates.length > 1) _blocked.add(t.key);
      for (final id in related) {
        if (await v3IsInactive(state, id)) {
          _blocked.add(t.key);
          break;
        }
      }
      if (_blocked.contains(t.key)) {
        _deniedEvents.addAll(related);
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
      if (link != null && archiveValid && link['event_id'] is String) {
        final id = link['event_id'] as String;
        final renewalBody = renewals['renewal:$id']?['body'];
        final renewsCurrent =
            renewalBody is Map &&
            renewalBody['request_id'] == link['request_id'] &&
            v3HashForRequest(renewalBody.cast<String, Object?>()) ==
                link['request_digest'];
        final delivered = candidates[id]?.tracking == true;
        if (!renewsCurrent &&
            !delivered &&
            !batches.containsKey('batch:$id') &&
            (link['phase'] == 'signed' ||
                (link['phase'] == 'delivered' &&
                    await state.read('ack:$id') != null))) {
          await v3Atomic(state, (tx) async {
            // Do not overwrite a concurrently changed durable claim.
            final current = await tx.read(linkKey);
            if (v3Hash(current) != v3Hash(link) ||
                (linkKey != t.key && await tx.read(t.key) != null)) {
              throw const V3StorageWait();
            }
            if (await tx.read('batch:$id') == null) {
              await tx.write('batch:$id', archived);
            }
          });
          approved.add(id);
        }
      }
      // A unique complete stored origin authorizes that event, irrespective of
      // whether this invocation's input chunk happens to mention its source.
      if (candidates.length == 1) {
        approved.add(candidates.keys.single);
      } else if (link != null && link['event_id'] is String) {
        final id = link['event_id'] as String;
        final ref = link['phase'] == 'prepared'
            ? link['event_ref']
            : link['request_ref'];
        final saved = ref is String ? await state.read(ref) : null;
        final event = link['phase'] == 'prepared'
            ? saved
            : saved == null
            ? null
            : _single(saved);
        if (t.slot['account_id'] is String &&
            t.slot['binding'] is Map &&
            event != null &&
            event['event_id'] == id &&
            _fullEventValid(event) &&
            t.matchesEvent(event) &&
            (link['phase'] == 'prepared' ||
                (t.matchesOrigin(saved!, event) &&
                    saved['request_id'] == link['request_id'] &&
                    v3HashForRequest(saved) == link['request_digest']))) {
          approved.add(id);
        }
      }
    }
    _allowedEvents.addAll(approved.difference(_deniedEvents));
    _normalEvents.removeAll(_campaignEvents);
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
    final selected = await v3Atomic<Map<String, Object?>?>(state, (tx) async {
      final link = await tx.read(_linkKeys[t.key] ?? t.key);
      if (link != null) {
        if (link['target'] is! Map ||
            !_matchesStoredDescriptor(link['target'] as Map, t)) {
          return null;
        }
        final id = link['event_id'];
        if (id is! String || !allowsEvent(id) || await v3IsInactive(tx, id)) {
          return null;
        }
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
        if (_storedEvents.contains(id) ||
            await tx.read('campaign_target_for:$id') != null ||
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
      final id = chosen['event_id'] as String;
      if (_deniedEvents.contains(id) || _storedEvents.contains(id)) {
        throw const V3StorageWait();
      }
      await _bind(tx, t, chosen['event_id'] as String, chosen);
      return chosen;
    });
    if (selected != null) {
      final id = selected['event_id'] as String;
      _campaignEvents.add(id);
      _allowedEvents.add(id);
    }
    return selected;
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
