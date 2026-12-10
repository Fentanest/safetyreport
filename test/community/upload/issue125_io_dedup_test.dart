// 이슈 125: 반복 SQLite I/O 제거 전후 수치 검증.
// - uploadStatus() V3 활성: local_dataset_id 조회 <= 1회 (이전 3~4회 -> 1회), ctx 없으면 0회
// - nextDueAt() V3 활성: local_dataset_id 조회 == 1회 (이전 2회 -> 1회)
// - _runUpload legacy 배치 전송: ingest_status 조회 배치당 1회 (이전 2회 -> 1회)
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/capture/community_capture.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/upload/community_uploader.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common/sqflite_logger.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../fake_account.dart';
import '../sharing_fixture.dart';
import '../uploader_test.dart' show FakeGate, FakeTokens, ackFor, adapter, kNs;

const _url = 'https://example.supabase.co';
const _owner = 'synthetic-owner-125';
const _dataset = 'synthetic-ds-125';
const _local = 'synthetic-local-125';
const _grant = '22222222-2222-4222-8222-222222222222';

class _OwnerAuth extends StubAuthService {
  @override
  Future<String?> sessionUserId() async => _owner;

  @override
  Future<String?> sessionFingerprint() async => normalContributor(_owner);
}

int _countMetaReads(List<SqfliteLoggerSqlEvent> events, String key) {
  var count = 0;
  for (final event in events) {
    final sql = event.sql.toLowerCase();
    final args = event.arguments;
    if (sql.contains('from meta') && args is List && args.contains(key)) {
      count++;
    }
  }
  return count;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Directory dir;
  late String dbPath;
  late CommunityStore store;
  late List<SqfliteLoggerSqlEvent> statements;
  late CommunityAuthService previousAuth;

  Map<String, Object?> activeContext() => {
    'contributor_fingerprint': normalContributor(_owner),
    'connection_id': '11111111-1111-4111-8111-111111111111',
    'writer_epoch': 3,
    'dataset_key': _dataset,
    'consent_grant_id': _grant,
    'policy_version': '2026-09-28.1',
    'consent_text_sha256': 'abc',
    'source_app': 'safetyreport-mobile',
    'source_mode': 'standalone',
  };

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    setUpSecureStorage();
    previousAuth = CommunityAuthService.instance;
    CommunityAuthService.instance = _OwnerAuth()
      ..setPhase(CommunityAccountPhase.connected);
    CommunityUploader.stagingBranchForTest = null;
    statements = [];
    dir = await Directory.systemTemp.createTemp('issue125-io-dedup-');
    dbPath = '${dir.path}/community.db';
    store = await CommunityStore.open(
      path: dbPath,
      scopeRoot: '$dbPath.scope',
      // Public logger API used by the SQL budget tests.
      // ignore: experimental_member_use
      factory: SqfliteDatabaseFactoryLogger(
        databaseFactoryFfi,
        options: SqfliteLoggerOptions(
          type: SqfliteDatabaseFactoryLoggerType.all,
          log: (event) {
            if (event is SqfliteLoggerSqlEvent) statements.add(event);
          },
        ),
      ),
    );
    await store.setContext(activeContext());
    await store.setMeta('local_dataset_id', _local);
    final v3State = SqlV3State(
      store.db,
      v3StateScope(owner: _owner, dataset: _dataset, local: _local),
    );
    await v3State.initialize();
  });

  tearDown(() async {
    CommunityUploader.stagingBranchForTest = null;
    CommunityAuthService.instance = previousAuth;
    await CommunityStore.closeForTest(dbPath);
    await dir.delete(recursive: true);
  });

  CommunityUploader makeUploader({
    required bool v3,
    http.Client? httpClient,
    int requestBudget = 10,
  }) {
    CommunityUploader.stagingBranchForTest = v3;
    return CommunityUploader(
      supabaseUrl: _url,
      publishableKey: 'pub',
      clientVersion: '2.8.0',
      gate: FakeGate(),
      tokens: FakeTokens(),
      sharing: AllowedSharing(),
      appMode: () async => AppMode.standalone,
      openStore: () async => store,
      httpClient: httpClient,
      requestBudget: requestBudget,
      now: () => DateTime.utc(2026, 12, 11, 12, 0),
      sleep: (_) async {},
    );
  }

  test(
    'uploadStatus() in V3 active mode reads meta local_dataset_id at most once (and 0 times without context)',
    () async {
      final uploader = makeUploader(v3: true);
      statements.clear();
      final status = await uploader.uploadStatus();
      expect(status.isV3, isTrue);
      expect(
        _countMetaReads(statements, 'local_dataset_id'),
        1,
        reason: 'V3 uploadStatus()는 local_dataset_id를 1회만 조회한다(이전 3~4회)',
      );

      await store.deactivateContext('test_inactive');
      statements.clear();
      final noCtxStatus = await uploader.uploadStatus();
      expect(noCtxStatus.isV3, isFalse);
      expect(
        _countMetaReads(statements, 'local_dataset_id'),
        0,
        reason: '활성 context가 없으면 local_dataset_id를 조회하지 않는다',
      );
    },
  );

  test(
    'nextDueAt() in V3 active mode reads meta local_dataset_id exactly once',
    () async {
      final uploader = makeUploader(v3: true);
      statements.clear();
      await uploader.nextDueAt();
      expect(
        _countMetaReads(statements, 'local_dataset_id'),
        1,
        reason: 'V3 nextDueAt()는 local_dataset_id를 1회만 조회한다(이전 2회)',
      );
    },
  );

  test(
    '_runUpload legacy 1-batch send reads meta ingest_status once (shared across _frontRows and _buildBatch)',
    () async {
      await store.setMeta(
        'ingest_status',
        jsonEncode({
          'contracts': [1, 2],
        }),
      );
      final scope = await UploadScope.read(
        projectNamespace: kNs,
        store: store,
      );
      final first = await capture(
        {...adapter('수용'), 'report_number': 'SPP-2612-1250001'},
        scope: scope,
        sourceReportId: 'R125-1',
        trigger: 'manual',
        store: store,
      );
      await markPersonalSave(first.eventId!, true, store: store);
      var sentRequests = 0;
      final client = MockClient((req) async {
        sentRequests++;
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'protocol': 1,
              'request_id': 'req-125',
              'results': [ackFor(first.eventId!, 'accepted')],
            }),
          ),
          200,
          headers: {'content-type': 'application/json'},
        );
      });
      addTearDown(client.close);

      final uploader = makeUploader(
        v3: false,
        httpClient: client,
        requestBudget: 1,
      );
      statements.clear();
      final result = await uploader.requestCommunityUpload('manual');
      expect(result.result, 'sent');
      expect(sentRequests, 1);
      expect(
        _countMetaReads(statements, 'ingest_status'),
        1,
        reason:
            '1배치 전송 시 _frontRows와 _buildBatch가 v2Ready를 공유해 1회만 조회한다(이전 2회)',
      );
    },
  );
}
