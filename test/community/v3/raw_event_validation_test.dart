import 'dart:convert';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/v3/wire.dart';
import 'package:safetyreport/community/v3/canonical.dart';
import 'upload_test.dart' as fixture;

String? failure(void Function() action) {
  try {
    action();
    return null;
  } on FormatException catch (e) {
    return e.message.toString();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  Map<String, Object?> envelope(List<Map<String, Object?>> events) =>
      v3Envelope(
        session: fixture.issued(),
        events: events,
        sequence: 1,
        runId: '11111111-1111-4111-8111-111111111111',
        version: '2.7.6',
        trigger: 'realtime',
      );
  Map<String, Object?> changedRaw(Map<String, Object?> changes) {
    final e = fixture.input();
    return {
      ...e,
      'raw': {...(e['raw'] as Map).cast<String, Object?>(), ...changes},
    };
  }

  for (final count in [1, 20]) {
    test(
      'pure validator and normal signer accept $count events without changing original signing bytes',
      () async {
        final body = envelope([
          for (var i = 0; i < count; i++)
            {
              ...fixture.input('synthetic-$i'),
              'event_id':
                  '00000000-0000-4000-8000-${i.toString().padLeft(12, '0')}',
              'source_revision': 1,
            },
        ]);
        final original = jsonEncode(body),
            bytes = signingBytes('POST', '/community-ingest-v3', body);
        var calls = 0;
        expect(failure(() => validateV3RawEvents(body)), isNull);
        final signed = await signV3Batch(body, (actual) async {
          calls++;
          expect(actual, bytes);
          return Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]);
        });
        expect(calls, 1);
        expect(signed.digest, sha256.convert(bytes).toString());
        expect(v3HashForRequest(signed.body), signed.digest);
        expect(jsonEncode(body), original);
      },
    );
  }
  for (final kind in ['empty', '21+bad', 'hash', 'size', 'too-large+bad']) {
    test(
      'original rejection order/value $kind precedes the signer and matches pure readonly validation',
      () async {
        final events = kind == 'empty'
            ? <Map<String, Object?>>[]
            : kind == '21+bad'
            ? List.generate(21, (_) => changedRaw({'sha256': 'wrong'}))
            : [
                changedRaw(switch (kind) {
                  'hash' => {'sha256': '0' * 64},
                  'size' => {'size': -1},
                  _ => {'body': 'x' * 1048577, 'size': -1, 'sha256': 'wrong'},
                }),
              ];
        final body = envelope(events), original = jsonEncode(envelope(events));
        var calls = 0;
        final expected = ['empty', '21+bad'].contains(kind)
            ? 'event_limit'
            : kind == 'too-large+bad'
            ? 'raw_too_large'
            : 'raw_hash_mismatch';
        expect(failure(() => validateV3RawEvents(body)), expected);
        await expectLater(
          signV3Batch(body, (_) async {
            calls++;
            return Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]);
          }),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'original error',
              expected,
            ),
          ),
        );
        expect(calls, 0);
        expect(jsonEncode(body), isNotEmpty);
        // Pure inspection did not rewrite any caller field.
        expect((jsonDecode(original) as Map)['events'], body['events']);
      },
    );
  }
}
