import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/v3/normal_due.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';
import 'normal_source_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late NormalSourceFixture f;
  setUp(() async {
    f = NormalSourceFixture();
    await f.open();
    f.now=DateTime.utc(2026,11,14);
  });
  tearDown(() => f.close());
  Future<DateTime?> due() => normalJournalNextDue(
    db: f.store.db,
    scope: f.scope,
    context: f.context,
    now: f.now,
  );
  test(
    'saved raw before any queue/head is durable due; published link removes it',
    () async {
      await f.seed(1);
      expect(await due(), isNull);
      await f.observe(1, 'new');
      expect(await f.state.entries('head:'), isEmpty);
      expect(await due(), f.now);
      await f.drainAll();
      expect(await due(), isNull);
    },
  );
  test(
    'link-before-head crash has queue due and journal retry/cooldown keeps exact due',
    () async {
      await f.seed(1);
      await f.observe(1, 'new');
      final obs = (await readNormalObservation(f.store.db, f.scope, f.id(1)))!;
      final later = f.now.add(const Duration(minutes: 2));
      await f.state.write('${f.bridge.retryPrefix}${obs.eventId}', {
        'next_retry_ms': later.millisecondsSinceEpoch,
      });
      expect(await due(), later);
      await f.state.write('retry', {
        'after_ms': later
            .add(const Duration(minutes: 1))
            .millisecondsSinceEpoch,
      });
      expect(await due(), later.add(const Duration(minutes: 1)));
      await f.state.remove('retry');
      await f.state.remove('${f.bridge.retryPrefix}${obs.eventId}');
      await f.bridge.link();
      expect(await f.state.entries('head:'), isEmpty);
      expect(await due(), f.now);
    },
  );
  test(
    'real block, pending private save and foreign grant do not schedule ready work',
    () async {
      await f.seed(1);
      await f.observe(1, 'new');
      await f.store.db.update('source_journal', {
        'personal_save_state': 'pending',
      });
      expect(await due(), isNull);
      await f.store.db.update('source_journal', {
        'personal_save_state': 'saved',
        'blocked_reason': 'raw_required',
      });
      expect(await due(), isNull);
      await f.store.db.update('source_journal', {
        'blocked_reason': null,
        'consent_grant_id': 'foreign',
      });
      expect(await due(), isNull);
    },
  );
}
