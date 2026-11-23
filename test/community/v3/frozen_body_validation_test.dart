import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/v3/frozen_read_validation.dart';
import 'package:safetyreport/community/v3/wire.dart';
import 'upload_test.dart' as f;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const id = '00000000-0000-4000-8000-000000000001';
  Map<String, Object?> original() => {
    ...v3Envelope(
      session: f.issued(),
      events: [
        {...f.input(), 'event_id': id, 'source_revision': 1},
      ],
      sequence: 1,
      runId: 'original-run',
      version: '2.7.6',
      trigger: 'realtime',
    ),
    'signature': 'original-p1363-text',
  };
  Map<String, Object?> copy(Map<String, Object?> value) =>
      (jsonDecode(jsonEncode(value)) as Map).cast<String, Object?>();
  final cases = <String, (String, String?)>{
    'valid': ('resend', null),
    'stored-decode': ('quarantine', 'decode_failure_json'),
    'future': ('quarantine', 'unsupported_version'),
    'key': ('quarantine', 'key_mismatch'),
    'scope': ('quarantine', 'scope_mismatch'),
    'binding-missing': ('wait', 'binding_unresolved'),
    'protocol': ('quarantine', 'decode_failure_shape'),
    'sequence': ('quarantine', 'decode_failure_shape'),
    'binding-changed': ('supersede', null),
    'bad-ack': ('quarantine', 'ack_batch_mismatch'),
  };
  for (final entry in cases.entries) {
    test(
      'original resume and pure frozen body preserve ${entry.key} rejection order/value',
      () async {
        final body = original(), state = f.Memory();
        Map<String, Object?>? ack;
        final binding = {
          for (final key in [
            'connection_id',
            'consent_grant_id',
            'writer_epoch',
          ])
            key: body[key],
        };
        switch (entry.key) {
          case 'stored-decode':
            body['_v3_decode_error'] = 'decode_failure_json';
            body['storage_version'] = 4;
          case 'future':
            body['storage_version'] = 4;
            body['events'] = [];
          case 'key':
            ((body['events'] as List).single as Map)['event_id'] = 'wrong';
            body['dataset_key'] = 'wrong';
          case 'scope':
            body['dataset_key'] = 'wrong';
            body['protocol'] = 0;
          case 'binding-missing':
            body.remove('connection_id');
            body['protocol'] = 0;
          case 'protocol':
            body['protocol'] = 0;
          case 'sequence':
            body['sequence'] = 0;
          case 'binding-changed':
            binding['writer_epoch'] = 8;
          case 'bad-ack':
            ack = {'protocol': 0};
        }
        final before = jsonEncode(body);
        final pure = inspectV3FrozenBodyReadOnly(
          id: id,
          body: body,
          ack: ack,
          expectedDataset: 'a' * 64,
          binding: binding,
          expectedOwner: f.issued().scope.fields['account_id'] as String,
        );
        final resume = await inspectV3ResumeReadOnly(
          state: state,
          id: id,
          body: body,
          ack: ack,
          expectedDataset: 'a' * 64,
          binding: binding,
          expectedOwner: f.issued().scope.fields['account_id'] as String,
        );
        expect((pure.kind, pure.reason), entry.value);
        expect((resume.kind, resume.reason), entry.value);
        expect(jsonEncode(body), before);
        expect(state.rows, isEmpty);
      },
    );
  }
  test(
    'inactive normal resume precedes corrupt body; pure historical body does not grant a resend',
    () async {
      final state = f.Memory();
      await state.write('quarantined:$id', {'reason': 'preserved'});
      final body = {'_v3_decode_error': 'decode_failure_json'};
      final normal = await inspectV3ResumeReadOnly(
        state: state,
        id: id,
        body: body,
        ack: null,
        expectedDataset: 'a' * 64,
        binding: null,
        expectedOwner: null,
      );
      final pure = inspectV3FrozenBodyReadOnly(
        id: id,
        body: body,
        ack: null,
        expectedDataset: 'a' * 64,
        binding: null,
        expectedOwner: null,
      );
      expect(normal.kind, 'skip');
      expect((pure.kind, pure.reason), ('quarantine', 'decode_failure_json'));
      expect(state.rows.keys, ['quarantined:$id']);
    },
  );
  test(
    'campaign body original rules and ACK validation remain available for readonly inspection only',
    () async {
      final body = copy(original())
        ..addAll({
          'purpose': 'campaign',
          'campaign_generation': 3,
          'manifest_version': 'historical',
        });
      final api = f.Api();
      final ack = await api.post(
        '/community-ingest-v3',
        body,
        compressed: true,
      );
      V3ResumeInspection inspect() => inspectV3FrozenBodyReadOnly(
        id: id,
        body: body,
        ack: ack,
        expectedDataset: 'a' * 64,
        binding: null,
        expectedOwner: body['account_id'] as String,
      );
      expect(inspect().kind, 'finalize');
      body.remove('manifest_version');
      expect(
        (inspect().kind, inspect().reason),
        ('quarantine', 'decode_failure_shape'),
      );
      expect(
        api.sent.length,
        1,
        reason: 'setup only; pure inspection performs zero HTTP',
      );
    },
  );
}
