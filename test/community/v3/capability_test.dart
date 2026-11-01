import 'dart:convert';
import 'dart:io';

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

  group('resolveV3Activation (A1-2 branches)', () {
    V3Activation decide({bool staging = false, Map<String, Object?>? live}) =>
        resolveV3Activation(
          isStagingBuild: staging,
          liveStatus: live,
          bundledAdvertiseV3: kBundledAdvertiseV3,
        );

    Map<String, Object?> advertised(List<int> contracts) => {
          'ingest': {'contracts': contracts},
        };

    test('[3] and [2,3] advertise v3 on any flavor', () {
      for (final contracts in [
        [3],
        [2, 3],
        [3, 4],
      ]) {
        expect(decide(live: advertised(contracts)), V3Activation.v3);
        expect(decide(staging: true, live: advertised(contracts)),
            V3Activation.v3);
      }
    });

    test('non-3 and malformed advertisements stay on v2 (production)', () {
      for (final contracts in [
        <int>[],
        [1, 2],
        [4],
        [2],
        [1],
      ]) {
        expect(decide(live: advertised(contracts)), V3Activation.v2);
      }
      for (final live in [
        <String, Object?>{},
        {'ingest': null},
        {'ingest': 'v3'},
        {'ingest': {'contracts': '3'}},
      ]) {
        expect(decide(live: live), V3Activation.v2);
      }
    });

    test('staging ignores advertisements (D24)', () {
      for (final live in [
        null,
        <String, Object?>{},
        advertised([]),
        advertised([2]),
        advertised([1]),
      ]) {
        expect(decide(staging: true, live: live), V3Activation.v3);
      }
    });

    test('fetch failure (null) splits by flavor default', () {
      expect(decide(live: null), V3Activation.v2);
      expect(decide(staging: true), V3Activation.v3);
    });

    test('no advertisement: staging keeps v3, production follows bundled default',
        () {
      expect(decide(staging: true), V3Activation.v3);
      expect(decide(), V3Activation.v2);
      expect(kBundledAdvertiseV3, isFalse,
          reason: 'bundled default denies v3 until the server advertises it');
    });

    test('bundled default mirrors contracts/community-ingest-v3/compat.json',
        () {
      final file = File('contracts/community-ingest-v3/compat.json');
      final json =
          (jsonDecode(file.readAsStringSync()) as Map).cast<String, Object?>();
      expect(json['advertise_v3'], kBundledAdvertiseV3,
          reason: 'flip the contract file and the gate constant together');
      expect(json['advertise_v3'], isFalse);
    });
  });
}
