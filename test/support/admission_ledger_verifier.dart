// Issue 100: verify the closed local `admissionTicket` diagnostic ledger.
//
// The verifier consumes the same `SR_U2` JSON lines the app writes and checks
// the admission ticket invariants:
//   A. single owner per lease kind (no second `acquired` while one is active),
//   B. complete release (no ticket stays active at the end),
//   C. no new SQL entry through a collector participation after it is sealed,
//   D. dead-owner takeover vs live-owner refusal shape (asserted by helpers),
//   plus a privacy check that only closed keys/enum values enter a record.
//
// It is intentionally independent of the producer: a broken producer
// (duplicate acquire, missing release) must make these checks throw.
import 'dart:convert';

import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';

class AdmissionLedgerVerifier {
  AdmissionLedgerVerifier({this.strictPrivacy = true});

  /// All valid `admissionTicket` records seen, in order.
  final List<Map<String, Object?>> events = [];

  /// Files a violation even while the ledger is still open when true.
  final bool strictPrivacy;

  /// Active ticket numbers per lease kind. A ticket is active after `acquired`
  /// and leaves the set on `released`/`expired`.
  final Map<String, Set<int>> _active = {};

  /// A collector ticket has been released/sealed; no further SQL may enter
  /// through its old participation.
  bool _collectorSealed = false;

  bool get collectorSealed => _collectorSealed;

  int get activeCount =>
      _active.values.fold<int>(0, (sum, tickets) => sum + tickets.length);

  Set<int> activeFor(AdmissionLeaseKind kind) =>
      Set<int>.unmodifiable(_active[kind.name] ?? const <int>{});

  static const _allowedKeys = {
    'v',
    'pid',
    'source',
    'seq',
    'event',
    'stage',
    'lease_kind',
    'holder_kind',
    'ticket',
    'reason',
  };

  static final _hashRef = RegExp(r'^h:[0-9a-f]{16}$');
  static final _uuid = RegExp(
    r'[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-'
    r'[0-9a-fA-F]{4}-[0-9a-fA-F]{12}',
  );

  static final _stageNames = {
    for (final stage in AdmissionTicketStage.values) stage.name,
  };
  static final _leaseKinds = {
    for (final kind in AdmissionLeaseKind.values) kind.name,
  };
  static final _holderKinds = {
    for (final holder in AdmissionHolderKind.values) holder.name,
  };
  static final _reasons = {
    for (final reason in AdmissionTicketReason.values) reason.name,
  };

  /// Feed one raw line (for example the `RuntimeDiagnostics.sink` argument).
  /// Non-admission lines are ignored, so this can be installed as the sink
  /// directly alongside another collector.
  void feed(String line) {
    if (!line.startsWith('${RuntimeDiagnostics.tag} ')) return;
    final Object? decoded;
    try {
      decoded = jsonDecode(line.substring(RuntimeDiagnostics.tag.length + 1));
    } on FormatException {
      return;
    }
    if (decoded is! Map) return;
    final row = decoded.cast<String, Object?>();
    if (row['event'] != RuntimeDiagEvent.admissionTicket.name) return;
    _validateShape(row);
    events.add(row);
    _track(row);
  }

  /// Feed every line already collected.
  void feedAll(Iterable<String> lines) {
    for (final line in lines) {
      feed(line);
    }
  }

  void _validateShape(Map<String, Object?> row) {
    if (strictPrivacy) {
      final extra = row.keys
          .where((key) => !_allowedKeys.contains(key))
          .toList();
      if (extra.isNotEmpty) {
        throw StateError(
          'admission ticket privacy violation: unexpected keys $extra',
        );
      }
      for (final key in const [
        'stage',
        'lease_kind',
        'holder_kind',
        'reason',
      ]) {
        final value = row[key];
        if (value is! String) {
          throw StateError('admission ticket missing closed $key: $row');
        }
      }
      if (!_stageNames.contains(row['stage'])) {
        throw StateError('unknown admission stage: ${row['stage']}');
      }
      if (!_leaseKinds.contains(row['lease_kind'])) {
        throw StateError('unknown lease kind: ${row['lease_kind']}');
      }
      if (!_holderKinds.contains(row['holder_kind'])) {
        throw StateError('unknown holder kind: ${row['holder_kind']}');
      }
      if (!_reasons.contains(row['reason'])) {
        throw StateError('unknown admission reason: ${row['reason']}');
      }
      if (row['event'] != RuntimeDiagEvent.admissionTicket.name) {
        throw StateError('unexpected admission event: ${row['event']}');
      }
      final source = row['source'];
      if (source is! String || !_hashRef.hasMatch(source)) {
        throw StateError('admission source must be a hash ref: $source');
      }
      for (final key in const ['v', 'pid', 'seq']) {
        if (row[key] is! int) {
          throw StateError('admission $key must be an int: $row');
        }
      }
      final ticket = row['ticket'];
      if (row['stage'] != AdmissionTicketStage.refused.name && ticket is! int) {
        throw StateError('admission ticket missing ticket id: $row');
      }
      // No UUID or arbitrary text may leak through any value.
      for (final value in row.values) {
        if (value is String && _uuid.hasMatch(value)) {
          throw StateError('admission record leaked a uuid: $value');
        }
      }
    }
  }

  void _track(Map<String, Object?> row) {
    final leaseKind = row['lease_kind']! as String;
    final stage = row['stage']! as String;
    final ticketValue = row['ticket'];
    final ticket = ticketValue is int ? ticketValue : null;
    final active = _active.putIfAbsent(leaseKind, () => <int>{});
    switch (stage) {
      case 'takeover':
        // A takeover marker never opens an active ticket by itself.
        break;
      case 'acquired':
        if (ticket == null) {
          throw StateError('invariant A/B: acquired without ticket id');
        }
        if (active.contains(ticket)) {
          throw StateError(
            'invariant A violated: ticket $ticket acquired twice '
            '($leaseKind)',
          );
        }
        if (active.isNotEmpty) {
          throw StateError(
            'invariant A violated: $leaseKind already has an active ticket '
            '${active.toList()} before ticket $ticket was acquired',
          );
        }
        active.add(ticket);
        break;
      case 'handed':
        // Ownership was handed over but the same ticket stays active.
        break;
      case 'released':
      case 'expired':
        if (ticket == null) {
          throw StateError('active ticket closed without a ticket id');
        }
        if (!active.remove(ticket)) {
          throw StateError(
            'invariant A violated: $leaseKind ticket $ticket was closed '
            'but was not active',
          );
        }
        if (leaseKind == AdmissionLeaseKind.personalSync.name &&
            row['holder_kind'] == AdmissionHolderKind.collector.name) {
          _collectorSealed = true;
        }
        break;
      case 'refused':
        // A refusal never creates an active ticket.
        break;
      default:
        throw StateError('unknown admission stage: $stage');
    }
  }

  /// Change C: a sealed collector participation allowed a new SQL entry.
  /// The test calls this with what actually happened at the SQL boundary.
  void recordSqlEntry({required bool entered}) {
    if (!_collectorSealed) return;
    if (entered) {
      throw StateError(
        'invariant C violated: SQL entered through a sealed collector '
        'participation',
      );
    }
  }

  /// Invariant B: no ticket may remain active when the run is over.
  void assertAllReleased() {
    if (activeCount != 0) {
      final remaining = {
        for (final entry in _active.entries)
          if (entry.value.isNotEmpty) entry.key: entry.value.toList(),
      };
      throw StateError(
        'invariant B violated: active admission tickets remain $remaining',
      );
    }
  }

  /// Invariant D helper: exactly one takeover with [reason] then `acquired`
  /// for the same ticket.
  Map<String, Object?> expectTakeover(
    AdmissionLeaseKind kind,
    AdmissionTicketReason reason, {
    AdmissionHolderKind? holder,
  }) {
    final index = events.indexWhere(
      (row) =>
          row['stage'] == AdmissionTicketStage.takeover.name &&
          row['lease_kind'] == kind.name &&
          row['reason'] == reason.name,
    );
    if (index < 0) {
      throw StateError(
        'invariant D: no takeover(${reason.name}) for ${kind.name}',
      );
    }
    final takeover = events[index];
    final next = events.indexWhere(
      (row) =>
          row['stage'] == AdmissionTicketStage.acquired.name &&
          row['lease_kind'] == kind.name &&
          row['ticket'] == takeover['ticket'],
      index + 1,
    );
    if (next < 0) {
      throw StateError(
        'invariant D: takeover(${reason.name}) without acquired',
      );
    }
    if (holder != null && takeover['holder_kind'] != holder.name) {
      throw StateError(
        'invariant D: takeover holder ${takeover['holder_kind']} != '
        '${holder.name}',
      );
    }
    return takeover;
  }

  /// Invariant D helper: a live other-owner refusal with [reason] and no new
  /// active owner in [kind].
  void expectRefusal(AdmissionLeaseKind kind, AdmissionTicketReason reason) {
    final matches = events.where(
      (row) =>
          row['stage'] == AdmissionTicketStage.refused.name &&
          row['lease_kind'] == kind.name &&
          row['reason'] == reason.name,
    );
    if (matches.isEmpty) {
      throw StateError(
        'invariant D: no refused(${reason.name}) for ${kind.name}',
      );
    }
    if (matches.any((row) => row.containsKey('ticket'))) {
      throw StateError(
        'invariant D: a refusal must not allocate an active ticket',
      );
    }
  }

  Iterable<Map<String, Object?>> stage(AdmissionTicketStage stage) =>
      events.where((row) => row['stage'] == stage.name);
}
