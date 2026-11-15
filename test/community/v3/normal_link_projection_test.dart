import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';
import 'normal_source_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'normal writer stores original capture-link observation projection unchanged',
    () async {
      final f = NormalSourceFixture();
      await f.open();
      try {
        await f.seed(1);
        await f.observe(1, 'new');
        final observation = (await readNormalObservation(
          f.store.db,
          f.scope,
          f.id(1),
        ))!;
        expect(await f.bridge.link(), 1);
        final rows = await f.state.entries(f.bridge.linkPrefix),
            link = rows.values.single;
        expect(link['journal_event_id'], observation.eventId);
        expect(link['journal_revision'], observation.revision);
        expect(link['source_id'], f.id(1));
        expect(
          link['raw_sha256'],
          ((await f.source.load(f.id(1))).snapshot!['raw'] as Map)['sha256'],
        );
        expect(link['captured_at'], observation.capturedAt);
        expect(link['capture_trigger'], 'realtime');
        expect(link['queue_item_id'], isNotEmpty);
        final projected = normalCaptureLinkObservationFields(observation);
        for (final field in projected.keys) {
          expect(link[field], projected[field], reason: field);
        }
        expect(projected.containsKey('scope'), false);
        expect(projected.containsKey('queue_item_id'), false);
      } finally {
        await f.close();
      }
    },
  );
}
