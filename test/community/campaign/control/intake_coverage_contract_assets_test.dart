import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../../support/control_v2_golden_driver.dart';

// Contract reference aggregation only. Runtime readers must actually inspect the
// cataloged artifacts; a status projection cannot be injected as a native verdict.
Map<String, String> _aggregate(
  Map catalog,
  Map<String, String> reads,
  List keys,
) {
  final sources = catalog['sources'] as List;
  final ids = sources.map((s) => s['id'] as String).toSet();
  if (reads.length != ids.length || !ids.containsAll(reads.keys)) {
    return {for (final k in keys) k as String: 'unreadable'};
  }
  const rank = {'absent': 0, 'present': 1, 'unreadable': 2, 'malformed': 3};
  final result = {for (final k in keys) k as String: 'absent'};
  for (final source in sources) {
    final key = source['readKey'] as String;
    var status = reads[source['id']]!;
    if (status == 'invalid' || status == 'unsupported') status = 'malformed';
    if (!rank.containsKey(status)) status = 'unreadable';
    if (rank[status]! > rank[result[key]]!) result[key] = status;
  }
  return result;
}

bool _eligible(Map<String, String> reads) =>
    reads.values.every((s) => s == 'absent');

void main() {
  final schema = loadControlV2Asset('schema.json');
  final catalog = loadControlV2Asset('intake-source-coverage.json');
  final fixtures =
      loadControlV2Asset('intake-coverage-fixtures.json')['cases'] as List;
  final sources = catalog['sources'] as List;
  final keys = schema['x-sourceEvidenceRules']['readKeys'] as List;
  final baseline = {for (final s in sources) s['id'] as String: 'absent'};

  test(
    'fixed source catalog covers14/version1 and orphan auth/secure anchors',
    () {
      expect(schema['contractRevision'], 'optlink-4.9');
      expect(keys, hasLength(14));
      expect(
        schema[r'$defs']['intakeReadSet']['properties']['version']['enum'],
        [1, 2],
      );
      expect(baseline, hasLength(68));
      expect(sources.map((s) => s['readKey']).toSet(), keys.toSet());
      expect(
        sources.singleWhere(
          (s) => s['id'] == 'sql.auth_preparation',
        )['readKey'],
        'sharedAuthAuthority',
      );
      expect(
        sources.singleWhere(
          (s) => s['id'] == 'secure.consent_history',
        )['readKey'],
        'sharedAccessEvidence',
      );
      expect(
        fixtures.map((f) => f['sourceId']).toList(),
        sources.map((s) => s['id']).toList(),
      );
      final bytes = File(
        'contracts/campaign-control-v2/intake-source-coverage.json',
      ).readAsBytesSync();
      expect(
        sha256.convert(bytes).toString(),
        schema['x-sourceEvidenceRules']['coverage']['catalogSha256'],
      );
      expect(jsonDecode(utf8.decode(bytes)), catalog);
      expect(_eligible(_aggregate(catalog, baseline, keys)), isTrue);
    },
  );

  for (final fixture in fixtures) {
    final id = fixture['sourceId'] as String;
    test('mandatory source singleton/read failure/reader removal: $id', () {
      for (final name in ['singleton', 'readFailure']) {
        final vector = fixture[name] as Map;
        final reads = {...baseline, id: vector['sourceStatus'] as String};
        expect(
          _eligible(_aggregate(catalog, reads, keys)),
          vector['expectedLegacyApproval'],
        );
      }
      for (final vector in (fixture['owner47Variants'] as List? ?? [])) {
        final reads = {...baseline, id: vector['sourceStatus'] as String};
        expect(_eligible(_aggregate(catalog, reads, keys)), isFalse,
            reason: vector['name'] as String);
      }
      final missing = {...baseline}..remove(id);
      expect(
        _eligible(_aggregate(catalog, missing, keys)),
        isFalse,
        reason: 'reader omission mutation must not default to absent',
      );
      for (final control in [
        'retainedCursorSingleton',
        'emptySchemaNoCursor',
        'personalRetrySingleton',
      ]) {
        if (fixture[control] != null) {
          final vector = fixture[control] as Map;
          expect(
            _eligible(
              _aggregate(catalog, {
                ...baseline,
                id: vector['sourceStatus'] as String,
              }, keys),
            ),
            vector['expectedLegacyApproval'],
          );
        }
      }
    });
  }

  test('unsupported and invalid residuals never become empty', () {
    for (final status in ['unsupported', 'invalid', 'unknown']) {
      expect(
        _eligible(
          _aggregate(catalog, {
            ...baseline,
            'secure.attestation_pending': status,
          }, keys),
        ),
        isFalse,
      );
    }
  });
}
