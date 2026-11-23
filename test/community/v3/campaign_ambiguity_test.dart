// Original I10e selection belongs to the retired campaign product. Retained:
// ambiguous old bodies never POST/adopt/ACK; normal work progresses, and all
// historical body/receipt bytes survive. Original source is in .reference/.
import 'package:flutter_test/flutter_test.dart';
import 'retired_campaign_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final kinds in [
    ['batch', 'batch'],
    ['batch', 'renewal'],
    ['renewal', 'batch'],
    ['renewal', 'renewal'],
  ]) {
    test(
      'I10e retired ambiguous ${kinds.join('+')} keeps original packets; normal work progresses once',
      () async {
        final f = RetiredCampaignFixture();
        await f.open();
        addTearDown(f.close);
        await f.seed(kinds, loseHead: true);
        await f.denied();
        await f.verify();
      },
    );
  }
  test(
    'I10e retired tracking plus renewal never allocates an old receipt request',
    () async {
      final f = RetiredCampaignFixture();
      await f.open();
      addTearDown(f.close);
      await f.seed(
        ['batch', 'renewal'],
        ack: true,
        loseHead: true,
        receipt: 'parse_pending',
      );
      await f.denied();
      await f.verify();
      expect(f.api.receiptBatchSizes, [1]);
    },
  );
}
