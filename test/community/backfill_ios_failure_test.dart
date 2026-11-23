import 'package:safetyreport/widgets/community_upload_panel.dart'
    show rawBackfillProgress;
// 아이폰의 공식 연결 실패(전송 오류·지원 대기)가 1회 전송(raw backfill)에서 신고별 실패 횟수·보류로
// 낮아지지 않고, 커서를 그대로 둔 채 정해진 안내와 함께 멈추는지 확인한다. Android 는 이전 분류 그대로다.
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import '../../scripts/check_raw_backfill.dart' as offline;
import 'package:safetyreport/community/raw_backfill.dart';
import 'package:safetyreport/services/official_ios_transport.dart';
import 'package:safetyreport/services/safepeople_client_identity.dart';
import 'package:safetyreport/services/server_error_message.dart';

class _Backend extends offline.FixtureBackend {
  _Backend(this.error);
  final Object Function() error;
  @override
  Future<Map<String, dynamic>> prepare(String id) async {
    if (id == 'A') throw error();
    return super.prepare(id);
  }
}

void main() {
  tearDown(() => debugDefaultTargetPlatformOverride = null);
  final failures = <String, Object Function()>{
    for (final code in [
      'interrupted',
      'tls',
      'locked',
      'future_unknown_code',
      'invalid_request',
      'body_limit',
    ])
      'T($code)': () => OfficialIosTransportException(code),
    'P': () => OfficialIosIdentityPending(),
  };
  for (final entry in failures.entries) {
    test(
      entry.key == 'P'
          ? 'iOS backfill pending keeps cursor attempts and progress notice'
          : 'iPhone ${entry.key} pauses without counting against the report',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        final items = MemoryBackfillItems();
        final runner = RawBackfill(
          load: () async => null,
          save: (m, s) async {},
          backend: _Backend(entry.value),
          items: items,
        );
        final result = await runner.run();
        expect(result!['state'], 'paused');
        expect(
          result['reason'],
          'network',
          reason: 'the reason code the server already knows',
        );
        expect(
          result['notice'],
          (entry.value() as UserFacingError).userMessage,
        );
        expect(
          rawBackfillProgress(result),
          contains((entry.value() as UserFacingError).userMessage),
        );
        expect(
          result['cursor'],
          0,
          reason: 'the report is retried, not skipped',
        );
        expect(items.items['A']!['attempts'], 0);
        expect(items.items['A']!['state'], isNot('hold'));
        expect(items.items['A']!.containsKey('transient_attempts'), isFalse);
      },
    );
  }
  test('Android keeps the earlier classification for the same error', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final items = MemoryBackfillItems();
    final runner = RawBackfill(
      load: () async => null,
      save: (m, s) async {},
      backend: _Backend(() => const OfficialIosTransportException('tls')),
      items: items,
    );
    final result = await runner.run();
    expect(result!.containsKey('notice'), isFalse);
    expect(
      items.items['A']!['attempts'],
      1,
      reason: 'unclassified error counts as before',
    );
  });
  test(
    'iOS item backfill failure keeps kind and allows following reports',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final items = MemoryBackfillItems();
      final runner = RawBackfill(
        load: () async => null,
        save: (m, s) async {},
        items: items,
        backend: _Backend(
          () => const OfficialIosTransportException('unsupported_host'),
        ),
      );
      final result = await runner.run();
      expect(items.items['A']!['official_failure_kind'], 'unsupported_host');
      expect(items.items['A']!['error'], 'raw_unavailable');
      expect(
        items.items['A']!['notice'],
        const OfficialIosTransportException('unsupported_host').userMessage,
      );
      expect(items.items['A']!['attempts'], 0);
      expect(result!['cursor'], greaterThan(0));
      expect(
        rawBackfillProgress(result),
        contains(
          const OfficialIosTransportException('unsupported_host').userMessage,
        ),
      );
      expect(
        items.items.values.where(
          (i) => i['state'] == 'stored' || i['state'] == 'queued',
        ),
        isNotEmpty,
      );
    },
  );
}
