// I10f: campaign candidate/audit selection was removed (D185/D206); old source
// text retained in .reference. The remaining normal admission, original bytes,
// receipt isolation, identity/revision and restart requirements execute here.
import 'package:flutter_test/flutter_test.dart';
import 'retired_campaign_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final kinds in [
    ['batch', 'batch'],
    ['batch', 'renewal'],
    ['renewal', 'renewal'],
  ]) {
    for (final boundary in ['first', 'next', 'restart']) {
      test(
        'I10f retired ${kinds.join('+')} at $boundary preserves evidence and permits one normal request',
        () async {
          final f = RetiredCampaignFixture();
          await f.open();
          addTearDown(f.close);
          await f.seed(kinds, loseHead: true);
          if (boundary != 'first') await f.denied();
          if (boundary == 'restart') await f.reopen();
          await f.verify();
        },
      );
    }
    test(
      'I10f normal cannot adopt retired ${kinds.join('+')} identities even for newly observed same source',
      () async {
        final f = RetiredCampaignFixture();
        await f.open();
        addTearDown(f.close);
        await f.seed(kinds);
        await f.verify(sameSource: true);
      },
    );
  }
  for (final variant in [
    'active-canonical',
    'canonical-only',
    'renewal',
    'head-loss',
    'reverse-index-loss',
    'off-chunk-tracking',
    'off-chunk-renewal',
    'inactive-canonical',
    'unknown-current-run',
  ]) {
    test(
      'I10f retired $variant is history only across normal send and reopen',
      () async {
        final f = RetiredCampaignFixture();
        await f.open();
        addTearDown(f.close);
        await f.seed(
          [
            variant == 'canonical-only'
                ? 'canonical'
                : variant.contains('renewal')
                ? 'renewal'
                : 'batch',
          ],
          ack: variant.contains('tracking'),
          loseHead: variant.contains('loss'),
          canonical: variant.contains('canonical'),
          inactive: variant.contains('inactive'),
          loseReverse: variant.contains('reverse'),
          receipt: 'parse_pending',
        );
        await f.vary(variant);
        await f.denied();
        await f.verify(sameSource: variant == 'canonical-only');
      },
    );
  }
}
