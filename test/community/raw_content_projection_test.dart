import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/capture/raw_ingest.dart';

void main() {
  test(
    'normal compactRawEvent and readonly original projection preserve exact keys without copying raw body',
    () {
      for (final client in [null, 'c' * 64]) {
        final event = {
          'raw': {'sha256': 'a' * 64, 'body': 'original-body'},
          'supplement_sha256': 'b' * 64,
          'client_observation_sha256': client,
          'other': 'preserve-original',
        };
        final before = jsonEncode(event),
            projected = rawEventContentProjection(event);
        final normal = jsonDecode(compactRawEvent(before)!) as Map;
        expect(normal, projected);
        expect(rawContentKey(normal), rawContentKey(event));
        expect(projected, {
          'compact': true,
          'raw': {'sha256': 'a' * 64},
          'supplement_sha256': 'b' * 64,
          'client_observation_sha256': client,
        });
        expect(jsonEncode(event), before);
        expect(compactRawEvent(jsonEncode(projected)), isNull);
      }
      expect(compactRawEvent('{'), isNull);
    },
  );
}
