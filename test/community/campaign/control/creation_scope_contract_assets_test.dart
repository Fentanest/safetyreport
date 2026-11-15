import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('D241 scope assets bind actual inventory and preserve unresolved gates', () {
    const prefix = 'contracts/campaign-control-v2/';
    final catalog = jsonDecode(File('${prefix}intake-source-coverage.json').readAsStringSync()) as Map;
    final scope = catalog['creationScope49'] as Map;
    final vectors = jsonDecode(File('${prefix}creation-scope-fixtures.json').readAsStringSync()) as Map;
    expect(scope['revision'], 'optlink-4.9');
    expect(scope['decision'], 'D241');
    expect(sha256.convert(File('$prefix${scope['document']}').readAsBytesSync()).toString(), scope['documentSha256']);
    expect((catalog['sources'] as List).length, 68);
    expect(scope['remainingGates'], isNotEmpty);
    final cases = vectors['cases'] as List;
    expect(cases.map((c) => c['id']).toList(), [for (var i = 1; i <= 13; i++) 'CS${i.toString().padLeft(2, '0')}']);
    expect(cases.every((c) => c['android'] == 'ACTUAL_REQUIRED_NOT_RUN'), isTrue);
    expect(cases[6]['expect']['normalGrantBeforeBothActivatedCount'], 0);
    expect(cases[9]['expect']['unfixedPathApprovedD228Count'], 0);
    expect(cases[11]['expect']['callMutatingIdOrCheckedReadCount'], 0);
    expect(vectors['killsMutations'], hasLength(10));
  });
}
