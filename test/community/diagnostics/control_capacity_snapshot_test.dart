import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/diagnostics/control_capacity_snapshot.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';

void main() {
  test(
    'missing metrics stay absent; zero, terminal/pin and cumulative counts remain distinct',
    () {
      expect(ControlCapacitySnapshot.tryParse(null), isNull);
      expect(ControlCapacitySnapshot.tryParse({'diag_v': 1}), isNull);
      final row = ControlCapacitySnapshot.tryParse({
        'diag_v': 2,
        'engine_kind': 'notification',
        'receipt_unacked': 0,
        'receipts_created_total_process': 25000,
        'tables': {
          'permit': {
            'total': 8,
            'live': 1,
            'terminal': 7,
            'pinned': 2,
            'terminal_reclaimable': 5,
          },
        },
      })!.toJson();
      expect(row['receipt_unacked'], 0);
      expect(row.containsKey('repair_pinned'), isFalse);
      expect((row['tables'] as Map)['permit'], {
        'total': 8,
        'live': 1,
        'terminal': 7,
        'pinned': 2,
        'terminal_reclaimable': 5,
      });
      expect(row['receipts_created_total_process'], 25000);
    },
  );
  test(
    'untrusted keys, account/token/number and invalid types never enter SR_U2',
    () {
      final lines = <String>[];
      RuntimeDiagnostics.sink = lines.add;
      addTearDown(() => RuntimeDiagnostics.sink = null);
      const secret = 'account@example.test bearer.eyJsecret SPP-2611-1234567';
      RuntimeDiagnostics.nativeSnapshot({
        'health': 'Ready',
        'processEpoch': secret,
        'engineId': secret,
        'controlCapacity': {
          'diag_v': 2,
          'engine_kind': secret,
          'owner_user_id': secret,
          'capacity_table': secret,
          'capacity_reasons': [secret, 'row_bytes'],
          'receipt_unacked': secret,
          'row_bytes': 16385,
          'actual_rows': -1,
          'recovery_registered': 'true',
          'storage_close_result': secret,
          'receipts_created_total_kind': {secret: 20000, 'notification': 23},
          'tables': {
            secret: {'total': 20000},
            'permit': {'total': 1, 'live': secret, secret: secret},
          },
        },
      });
      expect(lines, hasLength(1));
      expect(lines.single, isNot(contains(secret)));
      final record = jsonDecode(lines.single.substring('SR_U2 '.length)) as Map;
      final row = record['control_capacity'] as Map;
      expect(row['capacity_reasons'], ['row_bytes']);
      expect(row['row_bytes'], 16385);
      expect(row['receipts_created_total_kind'], {'notification': 23});
      expect(row['tables'], {
        'permit': {'total': 1},
      });
      for (final key in [
        'engine_kind',
        'capacity_table',
        'receipt_unacked',
        'actual_rows',
        'recovery_registered',
      ]) {
        expect(row.containsKey(key), isFalse);
      }
      expect(record['process_ref'], matches(r'^h:[0-9a-f]{16}$'));
    },
  );
  test('DTO is immutable and does not share mutable native collections', () {
    final native = {
      'diag_v': 2,
      'capacity_reasons': ['table_rows'],
    };
    final dto = ControlCapacitySnapshot.tryParse(native)!;
    (native['capacity_reasons'] as List).clear();
    expect(dto.toJson()['capacity_reasons'], ['table_rows']);
    expect(() => dto.toJson()['token'] = 'secret', throwsUnsupportedError);
  });
}
