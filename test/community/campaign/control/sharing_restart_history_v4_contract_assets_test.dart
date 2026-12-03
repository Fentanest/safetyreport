import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('F7 V4 appendix binds the full document and the restart scenarios', () {
    const root = 'contracts/campaign-control-v2';
    const document = 'SHARING-RESTART-HISTORY-V4.md';
    final fixture =
        jsonDecode(
              File(
                '$root/sharing-restart-history-golden.json',
              ).readAsStringSync(),
            )
            as Map<String, Object?>;
    expect(fixture['id'], 'F7-D251-V4');
    expect(fixture['executor'], 'dart_native');
    expect(fixture['document'], document);
    expect(
      sha256.convert(File('$root/$document').readAsBytesSync()).toString(),
      fixture['documentSha256'],
    );
    for (final index in ['README.md', 'EXECUTORS.md']) {
      expect(File('$root/$index').readAsStringSync(), contains(']($document)'));
    }
    expect(fixture['platforms'], {'android': 'runtime', 'ios': 'DEFERRED_IOS'});
    Map<String, Object?> offer(String source) => {
      'source': source,
      'ordinaryOffer': 0,
      'setupOffer': 1,
      'requestsBeforeConfirmation': 0,
      'movesBeforeColdStart': 0,
      'genesis': 1,
    };
    expect(
      fixture['cases'],
      unorderedEquals([
        offer('lost_family_with_product_counter'),
        offer('none_planned_with_matching_pin'),
        {'source': 'changed_source_before_begin', 'moves': 0},
        {'source': 'outstanding_upload_before_begin', 'moves': 0},
        {'source': 'unreadable_obligation', 'moves': 0},
        {
          'source': 'complete_then_response_lost',
          'secondManifest': 0,
          'secondGenesis': 0,
        },
      ]),
    );
  });
}
