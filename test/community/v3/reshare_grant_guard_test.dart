import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/capture/reshare.dart';
import 'package:safetyreport/community/upload/community_uploader.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'normal_source_fixture.dart';
import '../sharing_fixture.dart';
import '../uploader_test.dart' as legacy;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late NormalSourceFixture f;
  setUp(() async {
    f = NormalSourceFixture();
    await f.open();
  });
  tearDown(() => f.close());
  test(
    'old grant cached raw is rejected by value and never enters a new grant journal or queue',
    () async {
      await f.seed(1);
      await f.observe(1, 'old-grant-body');
      final before = await f.store.db.query('source_journal'),
          outbox = await f.store.db.query('outbox');
      f.context = {
        ...f.context,
        'consent_grant_id': '88888888-8888-4888-8888-888888888888',
      };
      await f.bind();
      await expectLater(
        issueReshare(f.id(1), store: f.store),
        throwsA(isA<ReshareGrantMismatch>()),
      );
      expect(await f.store.db.query('source_journal'), before);
      expect(await f.store.db.query('outbox'), outbox);
      expect((await f.collect()).inputs, isEmpty);
      expect(await f.store.db.query('v3_source_queue'), isEmpty);
    },
  );
  test(
    'same grant compatibility preserves original payload and observation time',
    () async {
      await f.seed(1);
      await f.observe(1, 'same-grant');
      final original = (await f.store.db.query('source_journal')).single;
      f.context = {
        ...f.context,
        'connection_id': '77777777-7777-4777-8777-777777777777',
        'writer_epoch': 8,
      };
      await f.bind();
      final id = (await issueReshare(f.id(1), store: f.store))!;
      final copy = (await f.store.db.query(
        'source_journal',
        where: 'event_id=?',
        whereArgs: [id],
      )).single;
      expect(copy['consent_grant_id'], original['consent_grant_id']);
      expect(copy['payload_json'], original['payload_json']);
      expect(copy['captured_at'], original['captured_at']);
      expect(
        (jsonDecode(copy['raw_event_json'] as String) as Map)['raw'],
        (jsonDecode(original['raw_event_json'] as String) as Map)['raw'],
      );
      expect(
        (await f.store.db.query(
          'source_journal',
          where: 'event_id=?',
          whereArgs: [original['event_id']],
        )).single,
        original,
      );
    },
  );
  test(
    'requestReshare checks all grants before making any same-grant partial clone',
    () async {
      await f.seed(2);
      await f.observe(2, 'older-consent');
      f.context = {
        ...f.context,
        'consent_grant_id': '88888888-8888-4888-8888-888888888888',
      };
      await f.bind();
      await f.observe(1, 'current-consent');
      final before = await f.store.db.query('source_journal'),
          outbox = await f.store.db.query('outbox');
      final uploader = CommunityUploader(
        sharing: AllowedSharing(),
        gate: legacy.FakeGate(),
        tokens: legacy.FakeTokens(),
        appMode: () async => AppMode.standalone,
        supabaseUrl: 'https://example.supabase.co',
        publishableKey: 'synthetic',
        clientVersion: 'test',
        openStore: () async => f.store,
      );
      await expectLater(
        uploader.requestReshare(),
        throwsA(isA<ReshareGrantMismatch>()),
      );
      expect(await f.store.db.query('source_journal'), before);
      expect(await f.store.db.query('outbox'), outbox);
      expect(await f.store.db.query('v3_source_queue'), isEmpty);
    },
  );
}
