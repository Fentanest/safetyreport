import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/v3/capability.dart';
import 'package:safetyreport/community/v3/client.dart';

void main() {
  for (final contracts in [
    [3],
    [2, 3],
    [3, 4],
  ]) {
    test('explicit v3 capability $contracts is accepted', () {
      expect(
        () => requireV3Capability({
          'ingest': {'contracts': contracts},
        }),
        returnsNormally,
      );
    });
  }
  for (final scenario in [
    (null, 'capability_unavailable', true),
    (<String, Object?>{}, 'capability_unavailable', true),
    (
      <String, Object?>{
        'ingest': {
          'contracts': ['3'],
        },
      },
      'capability_unavailable',
      true,
    ),
    (
      <String, Object?>{
        'ingest': {'contracts': <int>[]},
      },
      'ingest_stopped',
      true,
    ),
    (
      <String, Object?>{
        'ingest': {
          'contracts': [1, 2],
        },
      },
      'contract_unsupported',
      false,
    ),
    (
      <String, Object?>{
        'ingest': {
          'contracts': [4],
        },
      },
      'contract_unsupported',
      false,
    ),
  ]) {
    test('capability failure remains ${scenario.$2}', () {
      expect(
        () => requireV3Capability(scenario.$1),
        throwsA(
          isA<V3Failure>()
              .having((e) => e.code, 'code', scenario.$2)
              .having((e) => e.retryable, 'retryable', scenario.$3),
        ),
      );
    });
  }
}
