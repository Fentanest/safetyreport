// 이슈 156 1C-핵심: community_capture.dart 의 비완료 예외 경로 값 단언.
//
// eligible 차단(:473 pending/failed 재수집, :484 force·rawMissing, :496 codeBlocked
// 전환)을 되살리면 각 단언이 실패한다.
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/capture/community_capture.dart';
import 'package:safetyreport/community/capture/observation_rules.dart'
    show agencyCodeTooLong;

import '../uploader_test.dart' as legacy;
import '../v3/normal_source_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late NormalSourceFixture f;

  setUp(() async {
    f = NormalSourceFixture();
    await f.open();
  });
  tearDown(() => f.close());

  Map<String, Object?> inputFor(String label) => {
    ...legacy.adapter(label),
    'processing_status': label,
    'penalty_amount': '',
  };

  Future<CaptureResult> captureWithoutRaw(int index, String label) async =>
      capture(
        inputFor(label),
        sourceReportId: f.id(index),
        trigger: 'realtime',
        store: f.store,
        scope: await UploadScope.read(
          projectNamespace: f.scope.projectNamespace,
          store: f.store,
        ),
        now: f.now,
      );

  test(
    '비완료 신고: force·rawMissing·pending/failed 재수집·codeBlocked 전환이 모두 새 이벤트',
    () async {
      await f.seed(3);
      const label = '처리중';

      final first = await f.observe(
        1,
        'raw-path-same',
        adapterInput: inputFor(label),
      );
      expect(first.eligible, isFalse);

      // 직전 saved 가 failed 인 같은 내용 재수집 → 새 이벤트(:473).
      await markPersonalSave(first.eventId, false, store: f.store);
      final afterFailed = await f.observe(
        1,
        'raw-path-same',
        adapterInput: inputFor(label),
      );
      expect(afterFailed.eventId, isNotNull);
      expect(afterFailed.eventId, isNot(first.eventId));

      // force 재수집 → 같은 내용이어도 새 이벤트(:484).
      final forced = await f.observe(
        1,
        'raw-path-same',
        adapterInput: inputFor(label),
        force: true,
      );
      expect(forced.eventId, isNotNull);
      expect(forced.eventId, isNot(afterFailed.eventId));

      // 원문 원본이 없는 rawMode 캡처(rawMissing) → 새 blocked 이벤트(:484).
      final missing = await captureWithoutRaw(2, '취하');
      expect(missing.eventId, isNotNull);
      final missingRow = (await f.store.db.query(
        'source_journal',
        where: 'event_id=?',
        whereArgs: [missing.eventId],
      )).single;
      expect(missingRow['eligible'], 0);
      expect(missingRow['blocked_reason'], 'raw_required');

      // 길이 초과 기관코드(blocked) → 정상 코드 전환 → 새 이벤트(:496).
      final blocked = await f.observe(
        3,
        'raw-path-code',
        adapterInput: {...inputFor('이송'), 'agency_code': '9' * 33},
      );
      final blockedRow = (await f.store.db.query(
        'source_journal',
        where: 'event_id=?',
        whereArgs: [blocked.eventId],
      )).single;
      expect(blockedRow['blocked_reason'], 'blocked:$agencyCodeTooLong');
      final fixed = await f.observe(
        3,
        'raw-path-code',
        adapterInput: inputFor('이송'),
      );
      expect(fixed.eventId, isNotNull);
      expect(fixed.eventId, isNot(blocked.eventId));
      final fixedRow = (await f.store.db.query(
        'source_journal',
        where: 'event_id=?',
        whereArgs: [fixed.eventId],
      )).single;
      expect(fixedRow['blocked_reason'], isNull);
      expect(fixedRow['eligible'], 0);
      // payload sha 는 두 번 같아야 :496 전환 수리로만 새 이벤트가 나온다.
      expect(fixedRow['payload_sha256'], blockedRow['payload_sha256']);
    },
  );
}
