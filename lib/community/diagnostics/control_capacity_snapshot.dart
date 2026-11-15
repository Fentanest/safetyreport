/// Local control diagnostics only. No session/account/report text is accepted.
/// Missing native metrics stay absent; zero is emitted only when actually given.
class ControlCapacitySnapshot {
  ControlCapacitySnapshot._(this._fields);
  final Map<String, Object> _fields;
  static const _max = 0x7fffffffffffffff;
  static const engineKinds = {
    'foreground',
    'community_worker',
    'campaign_wake',
    'notification',
    'legacy',
    'scheduler',
    'unknown',
  };
  static const tables = {
    'control',
    'participant',
    'permit',
    'barrier',
    'intent',
    'delivery',
    'operation_receipt',
    'unit_retry',
    'evaluation_event',
    'request_stream',
    'request_producer',
    'request_head',
    'pending_outcome',
  };
  static const reasons = {
    'receipt_slots',
    'stream_slots',
    'table_rows',
    'row_bytes',
    'unresolved_head',
    'repair_pin',
    'cleanup_pending',
  };
  static const _counts = {
    'snapshot_elapsed_ms',
    'snapshot_wall_ms',
    'process_started_elapsed_ms',
    'receipts_created_total_process',
    'receipts_created_total_root',
    'receipts_acked_total',
    'receipts_replayed_total',
    'retired_reject_total',
    'receipt_unacked',
    'repair_pinned',
    'prepared_heads',
    'producer_tickets',
    'streams_active',
    'streams_quiescing',
    'streams_unknown',
    'accepted_through_w',
    'accepted_through_s',
    'requested_delta',
    'actual_rows',
    'row_bytes',
    'max_row_bytes',
    'pressure_first_wall_ms',
    'pressure_first_elapsed_ms',
    'pressure_last_enter_ms',
    'pressure_last_clear_ms',
    'pressure_episode_count',
    'dart_pending_requests',
    'dart_pending_cleanup',
    'dart_owners',
    'pending_outcome_unreported',
    'pending_outcome_applied',
    'pending_outcome_obsolete',
    'pending_outcome_not_run',
    'evaluation_req',
    'evaluation_scheduled',
    'evaluation_done',
    'next_recovery_due',
  };
  static int? _number(Object? v) => v is int && v >= 0 && v <= _max ? v : null;
  static String? _word(Object? v, Set<String> vocabulary) =>
      v is String && vocabulary.contains(v) ? v : null;

  /// Reject malformed required framing. Unknown keys/enum values never cross
  /// the release-log boundary and exception text is never inspected.
  static ControlCapacitySnapshot? tryParse(Object? value) {
    try {
      if (value is! Map || value['diag_v'] != 2) return null;
      final result = <String, Object>{'diag_v': 2};
      for (final key in _counts) {
        final n = _number(value[key]);
        if (n != null) result[key] = n;
      }
      final kind = _word(value['engine_kind'], engineKinds);
      if (kind != null) result['engine_kind'] = kind;
      final table = _word(value['capacity_table'], tables);
      if (table != null) result['capacity_table'] = table;
      final rawReasons = value['capacity_reasons'];
      if (rawReasons is List) {
        final checked = <String>{};
        for (final v in rawReasons) {
          final reason = _word(v, reasons);
          if (reason != null) checked.add(reason);
        }
        if (checked.isNotEmpty || rawReasons.isEmpty) {
          result['capacity_reasons'] = List<String>.unmodifiable(
            checked.toList()..sort(),
          );
        }
      }
      for (final key in ['capacity_wait', 'recovery_registered']) {
        if (value[key] is bool) result[key] = value[key] as bool;
      }
      final close = _word(value['storage_close_result'], {
        'closed',
        'failed',
        'unknown',
      });
      if (close != null) result['storage_close_result'] = close;
      final wake = _word(value['scheduler_wake_reason'], {
        'settle_commit',
        'ack',
        'gc',
        'bootstrap_ready',
        'process_recovery',
        'worker_start',
        'periodic_recovery',
        'due',
      });
      if (wake != null) result['scheduler_wake_reason'] = wake;
      final perKind = value['receipts_created_total_kind'];
      if (perKind is Map) {
        final checked = <String, int>{};
        for (final kind in engineKinds) {
          final n = _number(perKind[kind]);
          if (n != null) checked[kind] = n;
        }
        if (checked.isNotEmpty) {
          result['receipts_created_total_kind'] = Map<String, int>.unmodifiable(
            checked,
          );
        }
      }
      final rows = value['tables'];
      if (rows is Map) {
        final checked = <String, Object>{};
        for (final table in tables) {
          final raw = rows[table];
          if (raw is! Map) continue;
          final counts = <String, int>{};
          for (final key in [
            'total',
            'live',
            'terminal',
            'pinned',
            'terminal_reclaimable',
            'gc_deleted_total',
          ]) {
            final n = _number(raw[key]);
            if (n != null) counts[key] = n;
          }
          if (counts.isNotEmpty) {
            checked[table] = Map<String, int>.unmodifiable(counts);
          }
        }
        if (checked.isNotEmpty) {
          result['tables'] = Map<String, Object>.unmodifiable(checked);
        }
      }
      return ControlCapacitySnapshot._(
        Map<String, Object>.unmodifiable(result),
      );
    } catch (_) {
      return null;
    }
  }

  Map<String, Object> toJson() => _fields;
}
