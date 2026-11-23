// Original active campaign replay/renewal/target adoption is retired. D185/D206
// preserve history but execute no old feature; D211 normal same-source upload
// is new normal evidence. Original code is retained under .reference/.
import 'package:flutter_test/flutter_test.dart';
import 'retired_campaign_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final cached in [false, true]) {
    for (final headLoss in [false, true]) {
      test(
        'retired headless packet cached=$cached headLoss=$headLoss never resumes HTTP or allocates crypto',
        () async {
          final f = RetiredCampaignFixture();
          await f.open();
          addTearDown(f.close);
          await f.seed(
            ['batch'],
            ack: cached,
            loseHead: headLoss,
            canonical: true,
          );
          await f.reopen();
          await f.denied();
          await f.verify(sameSource: true);
        },
      );
    }
  }
  for (final variant in [
    'pending-adoption',
    'tracking-adoption',
    'finished-by-other-worker',
    'unique-renewal',
    'quarantined',
    'superseded',
    'changed-grant',
    'changed-owner',
    'new-manifest',
    'new-run',
    'lost-original-head',
    'seeded-reopen-sequence',
  ]) {
    test(
      'retired $variant leaves original scope and normal identity independent',
      () async {
        final f = RetiredCampaignFixture();
        await f.open();
        addTearDown(f.close);
        await f.seed(
          [variant.contains('renewal') ? 'renewal' : 'batch'],
          ack: variant.contains('tracking') || variant.contains('finished'),
          loseHead: variant.contains('lost'),
          inactive: variant.contains('quarantined'),
          canonical: true,
        );
        await f.vary(variant);
        await f.denied();
        await f.reopen();
        await f.denied();
        await f.verify();
      },
    );
  }
}
