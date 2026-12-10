// capture 트랜잭션·event 결정·server_completed·삭제·reshare 테스트 (네트워크 없음).
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:safetyreport/community/capture/capture_retry_store.dart';
import 'package:safetyreport/community/capture/community_capture.dart';
import 'package:safetyreport/community/capture/observation_rules.dart';
import 'package:safetyreport/community/capture/report_adapter.dart';
import 'package:safetyreport/community/capture/reshare.dart';
import 'package:safetyreport/community/capture/server_completed.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/models/report.dart';

Map<String, Object?> adapter({
  String status = '수용',
  String fine = '과태료: 40,000원',
  String progress = '수용',
  Map<String, Object?>? geo,
}) => {
  'processing_status': status,
  'penalty_amount': fine,
  'report_date': '2026-09-01',
  'response_date': '2026-09-10',
  'processing_agency': '서울특별시 중구청',
  'person_in_charge': '홍길동',
  'car_number': '12가3456',
  'violation_location': '서울특별시 중구 세종대로 110',
  'entry_value': '불법주정차신고',
  'penalty_points': '',
  'geocode': geo ?? {'status': 'pending'},
  'progress_status': progress,
};

Future<CommunityStore> openTestStore() async {
  sqfliteFfiInit();
  final dir = await Directory.systemTemp.createTemp('sr_t6_capture_');
  final path = '${dir.path}/community.db';
  final store = await CommunityStore.open(scopeRoot: '$path.scope', 
    path: path,
    factory: databaseFactoryFfi,
  );
  await store.setContext({
    'contributor_fingerprint': 'fp1',
    'connection_id': '11111111-1111-4111-8111-111111111111',
    'writer_epoch': 1,
    'dataset_key': 'ds1',
    'consent_grant_id': '22222222-2222-4222-8222-222222222222',
    'policy_version': '2026-09-28.1',
    'consent_text_sha256': 'abc',
    'source_app': 'safetyreport-mobile',
    'source_mode': 'standalone',
  });
  await store.setMeta('project_namespace', 'ns1');
  return store;
}

Future<void> closeTestStore(CommunityStore store) async {
  final path = store.path;
  await store.db.close();
  await CommunityStore.closeForTest(path);
  try {
    await Directory(File(path).parent.path).delete(recursive: true);
  } catch (_) {}
}

void main() {
  test(
    'later official rating changes payload hash and emits a new observation without cause',
    () async {
      final store = await openTestStore();
      try {
        final first = await capture(
          adapter(),
          scope: await UploadScope.read(projectNamespace: 'test', store: store),
          sourceReportId: 'R-rating',
          trigger: 'realtime',
          store: store,
        );
        final rated = {...adapter(), 'rating': 4, 'rating_cause': '비공개 사유'};
        final second = await capture(
          rated,
          scope: await UploadScope.read(projectNamespace: 'test', store: store),
          sourceReportId: 'R-rating',
          trigger: 'realtime',
          store: store,
        );
        expect(second.eventType, 'completed_observation');
        expect(second.payloadSha256, isNot(first.payloadSha256));
        expect(
          (await capture(
            rated,
            scope: await UploadScope.read(projectNamespace: 'test', store: store),
            sourceReportId: 'R-rating',
            trigger: 'realtime',
            store: store,
          )).eventId,
          isNull,
        );
        expect(buildPayload(rated)['rating'], 4);
        expect(buildPayload(rated).containsKey('rating_cause'), isFalse);
        expect(buildPayload({...rated, 'rating': 6})['rating'], isNull);
      } finally {
        await closeTestStore(store);
      }
    },
  );
  test('Report 신고번호 reaches the private capture adapter', () {
    final report = Report.fromJson({
      'ID': '40871819',
      '신고번호': 'SPP-2609-8000001',
      '처리상태': '수용',
      '별점': 5,
      '별점사유': '비공개',
    });
    expect(
      buildReportAdapterInput(report, '불법주정차신고')['report_number'],
      'SPP-2609-8000001',
    );
    expect(
      buildPayload(buildReportAdapterInput(report, '불법주정차신고'))['rating'],
      5,
    );
  });
  test('Report 원문 기관코드가 공유 payload 에 그대로 실린다 (observation-v3)', () {
    final report = Report.fromJson({
      'ID': '40871819',
      '처리상태': '수용',
      '처리기관': '서울특별시 중구청',
      '처리기관코드': 'B410002',
    });
    final input = buildReportAdapterInput(report, '불법주정차신고');
    expect(input['agency_code'], equals('B410002'));
    expect(buildPayload(input)['source_agency_code'], equals('B410002'));
    // 선행 0 보존·신규 형식 유지·없으면 null
    expect(
      buildPayload({...input, 'agency_code': '0123456'})['source_agency_code'],
      equals('0123456'),
    );
    expect(
      buildPayload({...input, 'agency_code': 'X-12'})['source_agency_code'],
      equals('X-12'),
    );
    expect(
      buildPayload({...input, 'agency_code': null})['source_agency_code'],
      isNull,
    );
    // REVIEW3 낮음-1: 32자를 넘는 신규 형식은 잘라서 보내지 않는다. 전송 payload
    // 에는 싣지 않지만(null), capture() 가 journal/outbox 에 명시적 사유로 기록한다.
    expect(
      buildPayload({...input, 'agency_code': 'N' * 33})['source_agency_code'],
      isNull,
    );
    expect(
      buildPayload({...input, 'agency_code': 'N' * 32})['source_agency_code'],
      equals('N' * 32),
    );
    expect(isAgencyCodeTooLong('N' * 33), isTrue);
    expect(isAgencyCodeTooLong('N' * 32), isFalse);
    expect(isAgencyCodeTooLong(null), isFalse);
  });
  test(
    'report number backfill emits one event without changing Observation hash',
    () async {
      final store = await openTestStore();
      try {
        final first = await capture(
          adapter(),
          scope: await UploadScope.read(projectNamespace: 'test', store: store),
          sourceReportId: 'R1',
          trigger: 'realtime',
          store: store,
        );
        final second = await capture(
          {...adapter(), 'report_number': 'SPP-2609-8000001'},
          scope: await UploadScope.read(projectNamespace: 'test', store: store),
          sourceReportId: 'R1',
          trigger: 'realtime',
          store: store,
        );
        expect(second.eventType, 'completed_observation');
        expect(second.payloadSha256, first.payloadSha256);
        final rows = await store.db.rawQuery(
          'SELECT report_number FROM source_journal WHERE event_id=?',
          [second.eventId],
        );
        expect(rows.single['report_number'], 'SPP-2609-8000001');
      } finally {
        await closeTestStore(store);
      }
    },
  );
  // 삭제 뒤 차단 표시(H-03)가 SharedPreferences 를 쓴다.
  setUp(() => SharedPreferences.setMockInitialValues({}));
  group('decideEvent', () {
    test('첫 eligible 관측은 completed_observation', () {
      expect(
        decideEvent(
          eligible: true,
          prevSha: null,
          prevEligible: null,
          payloadSha: 'a',
        ),
        equals('completed_observation'),
      );
    });
    test('같은 내용이면 이벤트 없음', () {
      expect(
        decideEvent(
          eligible: true,
          prevSha: 'a',
          prevEligible: true,
          payloadSha: 'a',
        ),
        isNull,
      );
    });
    test('내용이 바뀌면 completed_observation', () {
      expect(
        decideEvent(
          eligible: true,
          prevSha: 'a',
          prevEligible: true,
          payloadSha: 'b',
        ),
        equals('completed_observation'),
      );
    });
    // 2026-09-28: status_correction 발급 중단 — 적격이 아닌 관측은 prev 와 무관하게 이벤트 없음.
    test('적격→부적격도 이벤트 없음(중앙은 마지막 답변 유지)', () {
      expect(
        decideEvent(
          eligible: false,
          prevSha: 'a',
          prevEligible: true,
          payloadSha: 'b',
        ),
        isNull,
      );
    });
    test('처음부터 부적격이면 이벤트 없음(detail_status 만)', () {
      expect(
        decideEvent(
          eligible: false,
          prevSha: null,
          prevEligible: null,
          payloadSha: 'b',
        ),
        isNull,
      );
    });
    test('부적격→적격이면 completed_observation', () {
      expect(
        decideEvent(
          eligible: true,
          prevSha: 'a',
          prevEligible: false,
          payloadSha: 'b',
        ),
        equals('completed_observation'),
      );
    });
    // D528: 앱 캡처 경로(backupAllStatuses)는 eligible 을 보지 않고 백업 이벤트를 만든다.
    test('전 상태 백업 모드: 처음부터 부적격이어도 이벤트', () {
      expect(
        decideEvent(
          eligible: false,
          prevSha: null,
          prevEligible: null,
          payloadSha: 'b',
          backupAllStatuses: true,
        ),
        equals('completed_observation'),
      );
    });
    test('전 상태 백업 모드: 같은 내용이면 이벤트 없음', () {
      expect(
        decideEvent(
          eligible: false,
          prevSha: 'a',
          prevEligible: false,
          payloadSha: 'a',
          backupAllStatuses: true,
        ),
        isNull,
      );
    });
  });

  group('capture transaction', () {
    late CommunityStore store;
    setUp(() async => store = await openTestStore());
    tearDown(() async => closeTestStore(store));

    test('첫 capture: journal+outbox+report_latest+revision', () async {
      final r = await capture(
        adapter(),
        scope: await UploadScope.read(projectNamespace: 'ns1', store: store),
        sourceReportId: 'R1',
        trigger: 'realtime',
        store: store,
      );
      expect(r.eventType, equals('completed_observation'));
      expect(r.eventId, isNotNull);
      expect(r.sourceRevision, equals(1));
      final journals = await store.db.rawQuery(
        'SELECT * FROM source_journal WHERE event_id=?',
        [r.eventId],
      );
      expect(journals.length, equals(1));
      expect(journals.first['personal_save_state'], equals('pending'));
      expect(journals.first['parser_version'], equals('mobile-parser-13'));
      final outbox = await store.db.rawQuery(
        'SELECT * FROM outbox WHERE event_id=?',
        [r.eventId],
      );
      expect(outbox.length, equals(1));
      final latest = await store.db.rawQuery(
        'SELECT * FROM report_latest WHERE source_report_id=?',
        ['R1'],
      );
      expect(latest.length, equals(1));
      final detail = await store.db.rawQuery(
        'SELECT * FROM detail_status WHERE source_report_id=?',
        ['R1'],
      );
      expect(detail.first['c_now_label'], equals('수용'));
      expect(await store.meta('next_revision'), equals('2'));
    });

    Future<String> observeForDeletion(String id) async => (await capture(
      adapter(),
      scope: await UploadScope.read(projectNamespace: 'ns1', store: store),
      sourceReportId: id,
      trigger: 'realtime',
      store: store,
    )).eventId!;

    Future<Map<Object?, Object?>> deletionReasons() async => {
      for (final row in await store.db.query('source_journal'))
        row['event_id']: row['blocked_reason'],
    };

    test('D370 finishes old confirmed deletion before a new observation', () async {
      final old = await observeForDeletion('old-report');
      await store.setMeta(
        '${deletionKeyPrefix}old',
        '{"state":"confirmed","at":"2026-11-21T01:00:00.000Z"}',
      );
      final fresh = await observeForDeletion('new-report');
      expect(await applyPendingDeletion(store: store), true);
      expect(await deletionReasons(), {old: 'deleted_by_user', fresh: null});
      final outbox = await store.db.query(
        'outbox', where: 'event_id = ?', whereArgs: [fresh],
      );
      expect(outbox.single['state'], 'pending');
    });

    for (final field in ['consent_grant_id', 'connection_id']) {
      test('D370 preserves a new $field while finishing a pending deletion', () async {
        final old = await observeForDeletion('old-report');
        await beginDeletion(store: store);
        final during = await observeForDeletion('old-report-before-response');
        final priorContext = (await store.context())!;
        await store.setContext({
          for (final column in contextFields) column: priorContext[column],
          field: '33333333-3333-4333-8333-333333333333',
        });
        final fresh = await observeForDeletion('new-report');
        expect(await applyPendingDeletion(store: store), false);
        expect(await deletionReasons(), {old: null, during: null, fresh: null});
        await confirmDeletion(store: store);
        expect(await applyPendingDeletion(store: store), true);
        expect(await deletionReasons(), {
          old: 'deleted_by_user',
          during: 'deleted_by_user',
          fresh: null,
        });
        final outbox = await store.db.query(
          'outbox', where: 'event_id = ?', whereArgs: [fresh],
        );
        expect(outbox.single['state'], 'pending');
      });
    }

    test('confirmation of an older prepared marker includes captures before the reply', () async {
      final old = await observeForDeletion('old-report');
      final start = (await store.db.rawQuery(
        'SELECT max(rowid) AS boundary FROM source_journal',
      )).single['boundary'];
      await store.setMeta(
        '${deletionKeyPrefix}legacy',
        '{"state":"prepared","through_rowid":$start}',
      );
      final during = await observeForDeletion('old-report-before-response');
      await confirmDeletion(store: store);
      expect(await deletionReasons(), {
        old: 'deleted_by_user', during: 'deleted_by_user',
      });
    });

    test('이중 capture 없음: 같은 내용 두 번째는 이벤트 없음', () async {
      final r1 = await capture(
        adapter(),
        scope: await UploadScope.read(projectNamespace: 'ns1', store: store),
        sourceReportId: 'R1',
        trigger: 'realtime',
        store: store,
      );
      final r2 = await capture(
        adapter(),
        scope: await UploadScope.read(projectNamespace: 'ns1', store: store),
        sourceReportId: 'R1',
        trigger: 'realtime',
        store: store,
      );
      expect(r1.eventId, isNotNull);
      expect(r2.eventId, isNull);
      expect(r2.eventType, isNull);
      final count = await store.db.rawQuery(
        'SELECT COUNT(*) AS c FROM source_journal',
      );
      expect(count.first['c'], equals(1));
    });

    test('같은 신고를 다른 계정이 제출하면 별도 이벤트를 만든다 (2026-09-28 계정 규칙)', () async {
      // A의 제출 뒤 B로 context 전환: 파일 단위 포인터 때문에 B가 건너뛰면 안 된다.
      final r1 = await capture(
        adapter(),
        scope: await UploadScope.read(projectNamespace: 'ns1', store: store),
        sourceReportId: 'R1',
        trigger: 'realtime',
        store: store,
      );
      expect(r1.eventType, equals('completed_observation'));
      await store.setContext({
        'contributor_fingerprint': 'fp2',
        'connection_id': '22222222-2222-4222-8222-222222222222',
        'writer_epoch': 1,
        'dataset_key': 'ds2',
        'consent_grant_id': '33333333-3333-4333-8333-333333333333',
        'policy_version': '2026-09-28.1',
        'consent_text_sha256': 'def',
        'source_app': 'safetyreport-mobile',
        'source_mode': 'standalone',
      });
      final r2 = await capture(
        adapter(),
        scope: await UploadScope.read(projectNamespace: 'ns1', store: store),
        sourceReportId: 'R1',
        trigger: 'realtime',
        store: store,
      );
      expect(r2.eventType, equals('completed_observation'));
      expect(r2.eventId, isNot(equals(r1.eventId)));
      final rows = await store.db.rawQuery(
        'SELECT contributor_fingerprint, dataset_key FROM source_journal ORDER BY source_revision',
      );
      expect(rows.length, equals(2));
      expect(rows[0]['contributor_fingerprint'], equals('fp1'));
      expect(rows[1]['contributor_fingerprint'], equals('fp2'));
      expect(rows[1]['dataset_key'], equals('ds2'));
      // 타 계정 행은 reshare 후보가 아니다 (현 연결로 rebind 금지).
      expect(await reshareCandidates(store: store), equals(1));
      expect(await issueReshare('R1', store: store), isNotNull);
      // A 계정으로 돌아가면 A의 최신 행이 기준이 된다.
      await store.setContext({
        'contributor_fingerprint': 'fp1',
        'connection_id': '11111111-1111-4111-8111-111111111111',
        'writer_epoch': 1,
        'dataset_key': 'ds1',
        'consent_grant_id': '22222222-2222-4222-8222-222222222222',
        'policy_version': '2026-09-28.1',
        'consent_text_sha256': 'abc',
        'source_app': 'safetyreport-mobile',
        'source_mode': 'standalone',
      });
      final r3 = await capture(
        adapter(),
        scope: await UploadScope.read(projectNamespace: 'ns1', store: store),
        sourceReportId: 'R1',
        trigger: 'realtime',
        store: store,
      );
      expect(r3.eventId, isNull); // A는 이미 같은 내용을 냈다
    });

    // 2026-12-07 D528·D542(이슈 156): 비완료도 서버 백업 대상이므로 상태 변경도
    // 새 백업 이벤트(completed_observation)를 만든다. eligible 은 로컬 메타(0)로 남는다.
    test('상태 변경: 적격→취하도 백업 이벤트를 발급한다', () async {
      await capture(
        adapter(),
        scope: await UploadScope.read(projectNamespace: 'ns1', store: store),
        sourceReportId: 'R1',
        trigger: 'realtime',
        store: store,
      );
      final r = await capture(
        adapter(status: '취하', fine: '', progress: '취하'),
        scope: await UploadScope.read(projectNamespace: 'ns1', store: store),
        sourceReportId: 'R1',
        trigger: 'realtime',
        store: store,
      );
      expect(r.eventType, equals('completed_observation'));
      expect(r.eventId, isNotNull);
      expect(r.eligible, isFalse);
      final detail = await store.db.rawQuery(
        'SELECT * FROM detail_status WHERE source_report_id=?',
        ['R1'],
      );
      expect(detail.first['c_now_label'], equals('취하'));
      final journals = await store.db.rawQuery(
        'SELECT eligible, event_type FROM source_journal ORDER BY source_revision',
      );
      expect(journals.length, equals(2));
      expect(journals.last['eligible'], equals(0));
      expect(journals.last['event_type'], equals('completed_observation'));
      final outbox = await store.db.rawQuery(
        'SELECT state FROM outbox WHERE event_id=?',
        [r.eventId],
      );
      expect(outbox.single['state'], equals('pending'));
    });

    test('비완료 첫 캡처도 백업 이벤트·report_latest 를 기록한다', () async {
      final r = await capture(
        adapter(status: '처리중', fine: '', progress: '처리중'),
        scope: await UploadScope.read(projectNamespace: 'ns1', store: store),
        sourceReportId: 'R9',
        trigger: 'realtime',
        store: store,
      );
      expect(r.eventType, equals('completed_observation'));
      expect(r.eventId, isNotNull);
      expect(r.eligible, isFalse);
      final latest = await store.db.rawQuery(
        'SELECT event_id, eligible FROM report_latest WHERE source_report_id=?',
        ['R9'],
      );
      expect(latest.single['eligible'], equals(0));
      expect(latest.single['event_id'], equals(r.eventId));
      final detail = await store.db.rawQuery(
        'SELECT * FROM detail_status WHERE source_report_id=?',
        ['R9'],
      );
      expect(detail.length, equals(1));
    });

    test('context inactive 면 outbox 없이 journal 만', () async {
      await store.deactivateContext('test');
      final r = await capture(
        adapter(),
        scope: await UploadScope.read(projectNamespace: 'ns1', store: store),
        sourceReportId: 'R2',
        trigger: 'realtime',
        store: store,
      );
      expect(r.eventId, isNotNull);
      final outbox = await store.db.rawQuery(
        'SELECT * FROM outbox WHERE event_id=?',
        [r.eventId],
      );
      expect(outbox, isEmpty);
    });

    test('길이 초과 기관코드는 명시적 사유로 전송 제외된다 (REVIEW3 낮음-1)', () async {
      final r = await capture(
        {...adapter(), 'agency_code': 'N' * 33},
        scope: await UploadScope.read(projectNamespace: 'ns1', store: store),
        sourceReportId: 'LONG1',
        trigger: 'realtime',
        store: store,
      );
      expect(r.eventType, equals('completed_observation'));
      final journal = await store.db.rawQuery(
        'SELECT blocked_reason, payload_json FROM source_journal WHERE event_id=?',
        [r.eventId],
      );
      expect(
        journal.single['blocked_reason'],
        equals('blocked:source_agency_code_too_long'),
      );
      expect(
        (journal.single['payload_json'] as String).contains('N' * 33),
        isFalse,
      );
      final outbox = await store.db.rawQuery(
        'SELECT state, last_error_code FROM outbox WHERE event_id=?',
        [r.eventId],
      );
      expect(outbox.single['state'], equals('blocked'));
      expect(
        outbox.single['last_error_code'],
        equals('source_agency_code_too_long'),
      );
      // 같은 관측 반복 수집은 조용히 유지된다(저널 폭증 없음).
      final again = await capture(
        {...adapter(), 'agency_code': 'N' * 33},
        scope: await UploadScope.read(projectNamespace: 'ns1', store: store),
        sourceReportId: 'LONG1',
        trigger: 'realtime',
        store: store,
      );
      expect(again.eventType, isNull);
      // 32자 이내는 정상 pending 전송 후보가 된다.
      final ok = await capture(
        {...adapter(), 'agency_code': 'N' * 32},
        scope: await UploadScope.read(projectNamespace: 'ns1', store: store),
        sourceReportId: 'LONG2',
        trigger: 'realtime',
        store: store,
      );
      final okJournal = await store.db.rawQuery(
        'SELECT blocked_reason FROM source_journal WHERE event_id=?',
        [ok.eventId],
      );
      expect(okJournal.single['blocked_reason'], isNull);
      final okOutbox = await store.db.rawQuery(
        'SELECT state FROM outbox WHERE event_id=?',
        [ok.eventId],
      );
      expect(okOutbox.single['state'], equals('pending'));
    });

    test('원문 코드만 길어진 관측도 명시 기록된다 (REVIEW4 낮음)', () async {
      // 원문 코드 없음 → 33자: 전송 payload(코드 None)는 같아도 조용히
      // 버리지 않고 blocked 이벤트로 명시 기록한다(서버·PC와 1:1).
      final first = await capture(
        {...adapter(), 'agency_code': null},
        scope: await UploadScope.read(projectNamespace: 'ns1', store: store),
        sourceReportId: 'LONG-SAME',
        trigger: 'realtime',
        store: store,
      );
      expect(first.eventType, equals('completed_observation'));
      final blocked = await capture(
        {...adapter(), 'agency_code': 'N' * 33},
        scope: await UploadScope.read(projectNamespace: 'ns1', store: store),
        sourceReportId: 'LONG-SAME',
        trigger: 'realtime',
        store: store,
      );
      expect(blocked.eventType, equals('completed_observation'));
      final journal = await store.db.rawQuery(
        'SELECT blocked_reason, payload_json FROM source_journal WHERE event_id=?',
        [blocked.eventId],
      );
      expect(
        journal.single['blocked_reason'],
        equals('blocked:source_agency_code_too_long'),
      );
      expect(
        (journal.single['payload_json'] as String).contains('N' * 33),
        isFalse,
      );
      final outbox = await store.db.rawQuery(
        'SELECT state, last_error_code FROM outbox WHERE event_id=?',
        [blocked.eventId],
      );
      expect(outbox.single['state'], equals('blocked'));
      expect(
        outbox.single['last_error_code'],
        equals('source_agency_code_too_long'),
      );
      // 같은 장문 반복은 조용히 유지(이미 명시 기록됨).
      final again = await capture(
        {...adapter(), 'agency_code': 'N' * 33},
        scope: await UploadScope.read(projectNamespace: 'ns1', store: store),
        sourceReportId: 'LONG-SAME',
        trigger: 'realtime',
        store: store,
      );
      expect(again.eventType, isNull);
      final fixed = await capture(
        {...adapter(), 'agency_code': null},
        scope: await UploadScope.read(projectNamespace: 'ns1', store: store),
        sourceReportId: 'LONG-SAME',
        trigger: 'realtime',
        store: store,
      );
      expect(fixed.eventType, 'completed_observation');
      expect(fixed.payloadSha256, blocked.payloadSha256);
    });

    test('rebuild: staging 에 쓰고 report_latest 는 그대로', () async {
      final r = await capture(
        adapter(),
        scope: await UploadScope.read(projectNamespace: 'ns1', store: store),
        sourceReportId: 'R3',
        trigger: 'rebuild',
        rebuildRunId: 'run1',
        store: store,
      );
      expect(r.eventType, equals('completed_observation'));
      final staging = await store.db.rawQuery(
        'SELECT * FROM report_latest_staging WHERE run_id=?',
        ['run1'],
      );
      expect(staging.length, equals(1));
      final latest = await store.db.rawQuery(
        'SELECT * FROM report_latest WHERE source_report_id=?',
        ['R3'],
      );
      expect(latest, isEmpty);
      // 무변경 재관측 → 기존 포인터 carry-forward.
      final r2 = await capture(
        adapter(),
        scope: await UploadScope.read(projectNamespace: 'ns1', store: store),
        sourceReportId: 'R3',
        trigger: 'rebuild',
        rebuildRunId: 'run1',
        store: store,
      );
      expect(r2.eventId, isNull);
      final staging2 = await store.db.rawQuery(
        'SELECT * FROM report_latest_staging WHERE run_id=?',
        ['run1'],
      );
      expect(staging2.length, equals(1));
      expect(staging2.first['event_id'], equals(r.eventId));
    });

    test('revision 은 파일 전체 단조 (회전 뒤에도 초기화 안 됨)', () async {
      await capture(
        adapter(),
        scope: await UploadScope.read(projectNamespace: 'ns1', store: store),
        sourceReportId: 'R1',
        trigger: 'realtime',
        store: store,
      );
      await store.rotateDataset('test');
      final r = await capture(
        adapter(),
        scope: await UploadScope.read(projectNamespace: 'ns1', store: store),
        sourceReportId: 'R2',
        trigger: 'realtime',
        store: store,
      );
      expect(r.sourceRevision, equals(2));
    });

    test('markPersonalSave + reconcilePendingSaves', () async {
      final r = await capture(
        adapter(),
        scope: await UploadScope.read(projectNamespace: 'ns1', store: store),
        sourceReportId: 'R1',
        trigger: 'realtime',
        store: store,
      );
      await markPersonalSave(r.eventId, true, store: store);
      final row = await store.db.rawQuery(
        'SELECT personal_save_state AS s FROM source_journal WHERE event_id=?',
        [r.eventId],
      );
      expect(row.first['s'], equals('saved'));
      // D212: 시간과 같은 status만으로 원 개인 commit을 증명할 수 없다.
      final old = isoUtcForTest(
        DateTime.now().toUtc().subtract(const Duration(minutes: 11)),
      );
      await store.db.rawUpdate(
        "UPDATE source_journal SET personal_save_state='pending', captured_at=? WHERE event_id=?",
        [old, r.eventId],
      );
      var statusLookups=0;
      await expectLater(reconcilePendingSaves((id) async {statusLookups++;return '수용';},store:store),throwsUnsupportedError);
      expect(statusLookups,0);
      final row2 = await store.db.rawQuery(
        'SELECT personal_save_state AS s FROM source_journal WHERE event_id=?',
        [r.eventId],
      );
      expect(row2.first['s'], equals('pending'));
    });

    test('CaptureTracker 3회 연속 실패면 중단 신호', () {
      final t = CaptureTracker();
      expect(t.recordFailure(), isFalse);
      expect(t.recordFailure(), isFalse);
      expect(t.recordFailure(), isTrue);
      t.recordSuccess();
      expect(t.recordFailure(), isFalse);
    });

    test('retry 파일 add/remove/ids (원자 쓰기)', () async {
      final dir = await Directory.systemTemp.createTemp('sr_t6_retry_');
      final file = File('${dir.path}/community_capture_retry.json');
      await CaptureRetryStore.addIntent(file, 'R1', 'capture_pending');
      await CaptureRetryStore.addIntent(file, 'R2', 'capture_pending');
      expect(
        await CaptureRetryStore.captureRetryIds(file),
        equals({'R1', 'R2'}),
      );
      await CaptureRetryStore.removeIntent(file, 'R1');
      expect(await CaptureRetryStore.captureRetryIds(file), equals({'R2'}));
      await dir.delete(recursive: true);
    });

    test(
      'readRetrySnapshot + resolveAbsentFromList records outcome and preserves concurrent add',
      () async {
        final dir = await Directory.systemTemp.createTemp('sr_t6_retry_n1_');
        addTearDown(() async {
          if (await dir.exists()) await dir.delete(recursive: true);
        });
        final file = File('${dir.path}/community_capture_retry.json');
        await CaptureRetryStore.addIntent(file, 'MISSING-1', 'capture_pending');
        await CaptureRetryStore.addIntent(file, 'KEEP-2', 'capture_pending');

        // Take a snapshot before a concurrent add arrives for the same report.
        final snapshot = await CaptureRetryStore.readRetrySnapshot(file);
        expect(snapshot.keys.toSet(), equals({'MISSING-1', 'KEEP-2'}));
        expect(snapshot['MISSING-1'], hasLength(1));
        final oldEventId = snapshot['MISSING-1']!.single;

        // Concurrent add after snapshot must NOT be retired by resolveAbsentFromList.
        await CaptureRetryStore.addIntent(
          file,
          'MISSING-1',
          'rating_confirmed_refetch',
        );

        final resolvedAt = DateTime.utc(2026, 12, 10, 12, 0, 0);
        await CaptureRetryStore.resolveAbsentFromList(
          file,
          'MISSING-1',
          observed: snapshot['MISSING-1']!,
          now: resolvedAt,
        );

        final eventsDir = Directory('${file.path}.events-v1');
        // The old add from the snapshot was retired.
        expect(await File('${eventsDir.path}/$oldEventId.json').exists(), isFalse);

        // An ACK receipt with outcome: absent_from_official_list is recorded on disk.
        final records = [
          for (final entry in eventsDir.listSync().whereType<File>())
            if (entry.path.endsWith('.json'))
              jsonDecode(await entry.readAsString()) as Map<String, dynamic>,
        ];
        final acks = records
            .where(
              (r) =>
                  r['kind'] == 'ack' && r['source_report_id'] == 'MISSING-1',
            )
            .toList();
        expect(acks, hasLength(1));
        expect(acks.single['outcome'], equals('absent_from_official_list'));
        expect(acks.single['resolved_at'], equals('2026-12-10T12:00:00.000Z'));
        expect(acks.single['observed'], equals([oldEventId]));

        // The concurrent new add for MISSING-1 and KEEP-2 remain pending.
        final after = await CaptureRetryStore.readRetrySnapshot(file);
        expect(after.keys.toSet(), equals({'MISSING-1', 'KEEP-2'}));
        expect(after['MISSING-1'], hasLength(1));
        expect(after['MISSING-1']!.single, isNot(oldEventId));

        // Resolving the remaining add retires it too while keeping the store valid.
        await CaptureRetryStore.resolveAbsentFromList(
          file,
          'MISSING-1',
          observed: after['MISSING-1']!,
          now: resolvedAt,
        );
        expect(
          await CaptureRetryStore.captureRetryIds(file),
          equals({'KEEP-2'}),
        );
      },
    );

    for (final fault in ['repeated-cursor', 'duplicate-key', 'lost-scope']) {
      test(
        'manifest $fault preserves the previous snapshot and drops only its TEMP tables',
        () async {
          await store.db.insert('server_completed', {
            'dataset_key': 'ds-fenced',
            'key_prefix': 'previous',
            'fetched_at': 'fixture',
          });
          var calls = 0;
          final result = await refreshServerCompleted(
            datasetKey: 'ds-fenced',
            writerEpoch: 1,
            store: store,
            fetchPage: (after, limit) async {
              calls++;
              if (after == null) {
                return const ManifestPage(
                  keys: ['first'],
                  manifestToken: 'stable',
                  after: 'cursor',
                );
              }
              return ManifestPage(
                keys: [fault == 'duplicate-key' ? 'first' : 'second'],
                manifestToken: 'stable',
                after: fault == 'repeated-cursor' ? 'cursor' : null,
              );
            },
            commitAllowed: (_) async => fault != 'lost-scope',
          );
          expect(result, isFalse);
          expect(calls, 2);
          expect(
            (await store.db.query(
              'server_completed',
              where: 'dataset_key=?',
              whereArgs: ['ds-fenced'],
            )).single['key_prefix'],
            'previous',
          );
          expect(
            await store.db.rawQuery(
              "SELECT name FROM sqlite_temp_master WHERE name LIKE 'sr_manifest_%'",
            ),
            isEmpty,
          );
        },
      );
    }

    test('refreshServerCompleted: 교체·scope 기록·토큰 불일치 재시도', () async {
      var calls = 0;
      Future<ManifestPage?> ok(String? after, int limit) async {
        calls++;
        if (after == null) {
          return const ManifestPage(
            keys: ['aaaaaaaaaaaaaaaaaaaaaaaa', 'bbbbbbbbbbbbbbbbbbbbbbbb'],
            manifestToken: '7',
            after: 'bbbbbbbbbbbbbbbbbbbbbbbb',
          );
        }
        return const ManifestPage(
          keys: ['cccccccccccccccccccccccc'],
          manifestToken: '7',
        );
      }

      final okResult = await refreshServerCompleted(
        datasetKey: 'ds1',
        writerEpoch: 1,
        fetchPage: ok,
        store: store,
      );
      expect(okResult, isTrue);
      expect(calls, equals(2));
      final rows = await store.db.rawQuery(
        'SELECT * FROM server_completed WHERE dataset_key=?',
        ['ds1'],
      );
      expect(rows.length, equals(3));
      expect(await store.meta('manifest_scope'), equals('ds1:1'));

      Future<ManifestPage?> flapping(String? after, int limit) async {
        if (after == null) {
          return ManifestPage(
            keys: const ['dddddddddddddddddddddddd'],
            manifestToken: '8',
            after: 'cursor1',
          );
        }
        return const ManifestPage(
          keys: ['eeeeeeeeeeeeeeeeeeeeeeee'],
          manifestToken: '9',
        );
      }

      final fail = await refreshServerCompleted(
        datasetKey: 'ds1',
        writerEpoch: 2,
        fetchPage: flapping,
        store: store,
      );
      expect(fail, isFalse);
      // 실패해도 기존 manifest 는 그대로.
      final rows2 = await store.db.rawQuery(
        'SELECT * FROM server_completed WHERE dataset_key=?',
        ['ds1'],
      );
      expect(rows2.length, equals(3));
    });

    test(
      'onContributionsDeleted: 대기 blocked·이전 journal 표시·manifest 비움',
      () async {
        await capture(
          adapter(),
          scope: await UploadScope.read(projectNamespace: 'ns1', store: store),
          sourceReportId: 'R1',
          trigger: 'realtime',
          store: store,
        );
        await store.db.insert('server_completed', {
          'dataset_key': 'ds1',
          'key_prefix': 'a' * 24,
          'fetched_at': isoUtcForTest(DateTime.now().toUtc()),
        });
        await onContributionsDeleted(
          deletedAt: DateTime.now().toUtc().add(const Duration(seconds: 1)),
          store: store,
        );
        final outbox = await store.db.rawQuery('SELECT state FROM outbox');
        expect(outbox.first['state'], equals('blocked'));
        final journal = await store.db.rawQuery(
          'SELECT blocked_reason AS b FROM source_journal',
        );
        expect(journal.first['b'], equals('deleted_by_user'));
        final manifest = await store.db.rawQuery(
          'SELECT * FROM server_completed',
        );
        expect(manifest, isEmpty);
        // 삭제 뒤 reshare 후보 0.
        expect(await reshareCandidates(store: store), equals(0));
      },
    );

    test('issueReshare: payload·captured_at 유지, 새 revision', () async {
      final r = await capture(
        adapter(),
        scope: await UploadScope.read(projectNamespace: 'ns1', store: store),
        sourceReportId: 'R1',
        trigger: 'realtime',
        store: store,
      );
      final id = await issueReshare('R1', store: store);
      expect(id, isNotNull);
      final rows = await store.db.rawQuery(
        'SELECT * FROM source_journal WHERE event_id=?',
        [id],
      );
      final orig = await store.db.rawQuery(
        'SELECT * FROM source_journal WHERE event_id=?',
        [r.eventId],
      );
      expect(rows.first['event_type'], equals('reshare'));
      expect(rows.first['payload_json'], equals(orig.first['payload_json']));
      expect(rows.first['captured_at'], equals(orig.first['captured_at']));
      expect(
        rows.first['source_revision'],
        equals((r.sourceRevision ?? 0) + 1),
      );
      expect(await reshareCandidates(store: store), equals(1));
    });

    // 2026-12-07 D528·D542(이슈 156): server_completed 적중 여부와 무관하게 비완료도
    // 백업 이벤트를 발급한다. 표·manifest 신선도 검사는 그대로 유지한다.
    test('server_completed hit: 첫 비적격도 백업 이벤트를 발급한다', () async {
      final prefix = sourceReportKeyPrefix('RX');
      await store.db.insert('server_completed', {
        'dataset_key': 'ds1',
        'key_prefix': prefix,
        'fetched_at': isoUtcForTest(DateTime.now().toUtc()),
      });
      final r = await capture(
        adapter(status: '처리중', fine: '', progress: '처리중'),
        scope: await UploadScope.read(projectNamespace: 'ns1', store: store),
        sourceReportId: 'RX',
        trigger: 'realtime',
        store: store,
      );
      expect(r.eventType, equals('completed_observation'));
      expect(r.eventId, isNotNull);
      expect(r.eligible, isFalse);
      final detail = await store.db.rawQuery(
        'SELECT * FROM detail_status WHERE source_report_id=?',
        ['RX'],
      );
      expect(detail.length, equals(1));
    });
  });
}

String isoUtcForTest(DateTime t) {
  final u = t.toUtc();
  String two(int v) => v.toString().padLeft(2, '0');
  String three(int v) => v.toString().padLeft(3, '0');
  return '${u.year.toString().padLeft(4, '0')}-${two(u.month)}-${two(u.day)}T${two(u.hour)}:${two(u.minute)}:${two(u.second)}.${three(u.millisecond)}Z';
}
