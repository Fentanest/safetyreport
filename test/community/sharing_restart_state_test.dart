// D274 I0-6: wire values are exactly the closed lists of the design (v4.2 §5.2 I0-1·I0-3·I0-4).
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/sharing_restart_state.dart';

void main() {
  test('verdict wire values are the five targets of I0-1', () {
    expect(SharingRestartVerdict.values.map((v) => v.wire).toList(), [
      'reset_without_workflow',
      'unbound_damage',
      'damaged_after_recovery',
      'control_row_unreadable',
      'source_mismatch_during_recovery',
    ]);
    for (final v in SharingRestartVerdict.values) {
      expect(SharingRestartVerdict.fromWire(v.wire), v);
    }
    expect(SharingRestartVerdict.fromWire('not_eligible'), isNull);
    expect(SharingRestartVerdict.fromWire(null), isNull);
  });

  test(
    'source reasons are recomputed facts only (no bundled or I/O-mixed reasons)',
    () {
      expect(SharingRestartSourceReason.values.map((v) => v.wire).toSet(), {
        'source_community_absent',
        'source_uuid_absent',
        'auth_scope_inconsistent',
        'bound_incarnation_mismatch',
      });
      for (final mixed in [
        'source_unreadable',
        'auth_unreadable',
        'source_changed',
        'authority_required_but_absent',
        'source_malformed',
        'unsupported_source',
      ]) {
        expect(
          SharingRestartSourceReason.fromWire(mixed),
          isNull,
          reason: mixed,
        );
      }
    },
  );

  test('refusal wire values are the I0-3 closed list, unique', () {
    final wires = SharingRestartRefusal.values.map((v) => v.wire).toList();
    expect(wires.toSet().length, wires.length);
    expect(wires.toSet(), {
      'healthy',
      'recovery_in_progress',
      'archive_or_candidate_mismatch',
      'quarantine_unfinished',
      'unsupported_schema',
      'legacy_adoption_in_progress',
      'recovery_pending',
      'archive_orphan',
      'control_family_lost',
      'journal_unreadable',
      'probe_io_failed',
      'probe_changed_while_reading',
      'probe_unexpected',
      'lineage_unclassified',
      'port_missing',
      'port_threw',
      'port_reply_malformed',
      'quarantine_manifest_invalid',
      'transfer_unresolved',
      'transfer_in_progress',
      'personal_account_change',
      'deletion_pending',
      'shared_store_unreadable',
      'official_scope_pending',
      'kakao_unlinked',
      'not_android',
      'source_reason_changed',
    });
    for (final v in SharingRestartRefusal.values) {
      expect(SharingRestartRefusal.fromWire(v.wire), v);
    }
  });
}
