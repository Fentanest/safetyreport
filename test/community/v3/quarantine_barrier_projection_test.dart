import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'upload_test.dart' as fixture;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'normal quarantine stores independent original content, binding and revision barriers',
    () async {
      final state = fixture.Memory();
      await state.write('rev:source', {'max': 17});
      await quarantineEntry(
        state,
        keyId: 'original-event',
        reason: 'original-hold',
        sourceReportId: 'source',
        rawSha256: 'a' * 64,
        supplementSha256: 'b' * 64,
        connectionId: 'original-C',
        consentGrantId: 'original-G',
        writerEpoch: 7,
        quarantinedAtMs: 1234,
        observation: {
          'source_revision': 11,
          'journal_event_id': 'original-journal',
          'journal_revision': 9,
          'head_namespace': '',
          'created_at_ms': 1000,
        },
      );
      final key = quarantineGuardKey(
        sourceReportId: 'source',
        rawSha256: 'a' * 64,
        supplementSha256: 'b' * 64,
        connectionId: 'original-C',
        consentGrantId: 'original-G',
        writerEpoch: 7,
      );
      final original = (await v3UnresolvedIntents(
        state,
        key,
      ))['original-event']!;
      expect(original['source_report_id'], 'source');
      expect(original['raw_sha256'], 'a' * 64);
      expect(original['supplement_sha256'], 'b' * 64);
      expect(original['connection_id'], 'original-C');
      expect(original['consent_grant_id'], 'original-G');
      expect(original['writer_epoch'], 7);
      expect(original['source_revision'], 11);
      expect(original['journal_event_id'], 'original-journal');
      expect(original['journal_revision'], 9);
      expect(original['floor_revision'], 17);
      expect(original['quarantined_event_id'], 'original-event');
      expect(original['quarantined_at_ms'], 1234);
    },
  );
}
