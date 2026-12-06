// 이슈 156 1C-핵심: 취하·처리 중·이송·보완요청·기타(비완료) 신고도 서버 백업 대상이다.
//
// 수리(eligible 차단 제거)를 빼면 실패하도록 값으로 단언한다:
// - 비완료 5종 캡처 → normal_capture_bridge → V3 업로드 → not_public 영수증 정산
// - 비완료 원문이 바뀌지 않은 증분 재캡처는 중복 이벤트를 만들지 않음
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/v3/normal_backlog.dart';

import '../uploader_test.dart' as legacy;
import 'normal_source_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late NormalSourceFixture f;

  setUp(() async {
    f = NormalSourceFixture();
    await f.open();
  });
  tearDown(() => f.close());

  Future<NormalUploadBacklog> backlog() => readNormalUploadBacklog(
    db: f.store.db,
    namespace: f.scope.projectNamespace,
    local: f.scope.localDatasetId,
    context: f.context,
    owner: f.scope.ownerId,
  );

  Map<String, Object?> inputFor(String label) => {
    ...legacy.adapter(label),
    'processing_status': label,
    'penalty_amount': '',
  };

  test(
    '비완료 5종도 캡처→V3 업로드→not_public 정산되어 owed=5/completed=5/pending=0/cannotSend=0',
    () async {
      // processing, withdrawn, transferred, supplement, other(표에 없는 상태)
      const statuses = ['처리중', '취하', '이송', '보완요청', '진행'];
      await f.seed(statuses.length);
      f.server.receiptState = 'not_public';

      for (var i = 0; i < statuses.length; i++) {
        final captured = await f.observe(
          i + 1,
          'raw-${statuses[i]}',
          adapterInput: inputFor(statuses[i]),
        );
        expect(captured.eligible, isFalse, reason: statuses[i]);
        final row = (await f.store.db.query(
          'source_journal',
          where: 'event_id=?',
          whereArgs: [captured.eventId],
        )).single;
        expect(row['eligible'], 0, reason: statuses[i]);
        expect(row['event_type'], 'completed_observation');
        expect(row['raw_event_json'], isNotNull);
      }

      await f.drainAll();

      final sent = f.server.sent
          .expand((batch) => batch['events'] as List)
          .cast<Map>()
          .toList();
      expect(sent, hasLength(5));

      final result = await backlog();
      expect(
        [
          result.owed,
          result.completed,
          result.published,
          result.pending,
          result.cannotSend,
        ],
        [5, 5, 0, 0, 0],
      );
    },
  );

  test('처리 중 신고 원문이 그대로면 증분 재캡처는 중복 이벤트를 만들지 않는다', () async {
    await f.seed(1);
    final first = await f.observe(
      1,
      'raw-processing-same',
      adapterInput: inputFor('처리중'),
      expectEvent: true,
    );
    final second = await f.observe(
      1,
      'raw-processing-same',
      adapterInput: inputFor('처리중'),
      expectEvent: false,
    );
    expect(second.eventId, isNull);
    expect(second.eventType, isNull);
    final rows = await f.store.db.query(
      'source_journal',
      where: 'source_report_id=?',
      whereArgs: [f.id(1)],
    );
    expect(rows, hasLength(1));
    expect(rows.single['event_id'], first.eventId);

    // force 재수집은 같은 내용이어도 새 이벤트를 만든다(비완료 예외 경로).
    final forced = await f.observe(
      1,
      'raw-processing-same',
      adapterInput: inputFor('처리중'),
      force: true,
    );
    expect(forced.eventId, isNotNull);
    expect(forced.eventId, isNot(first.eventId));
  });
}
