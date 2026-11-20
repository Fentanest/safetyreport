import '../sharing_fixture.dart';
// M4c: uploader → work_log begin 배선과 서버 W3 `/logs/join` matched 조건.
//
// 결정표·불변식은 .team/status/sonnet-m1f.md 의 "M4c 배선·통합" 절(MW1~MW6).
// 서버 술어 근거: map-ops 4bcc1e5 `20261028125200_v3_console_read_dtos.sql:56-108`
// (`ops.v3_diagnostics_join`). 서버를 실행하지 않고, 같은 4개 조건을 시험 안의
// 순수 오라클로 평가해 클라이언트가 만든 키가 matched 조건을 만족/위반하는지
// 본다. 시간 근사는 없다.
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/upload/community_uploader.dart';
import 'package:safetyreport/community/v3/run_identity.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/services/work_log.dart';
import 'package:safetyreport/widgets/community_upload_panel.dart';

class _Gate implements CommunityGateCheck {
  _Gate({this.fresh = true});
  bool fresh;
  @override
  Future<bool> requireFresh() async => fresh;
  @override
  String? get blockedState => fresh ? null : 'consent_required';
  @override
  void invalidate(String reason) {}
}

class _Tokens implements CommunityTokenSource {
  @override
  Future<CommunityTokenResult> getAccessTokenResult({String? rejected}) async =>
      const CommunityTokenResult(CommunityTokenStatus.ok, 'tok');
}

/// `ops.v3_diagnostics_join` 와 같은 4개 조건. 입력은 서버가 받는 행의 키뿐이다.
String joinState({
  required Set<String> workLogRunIds,
  required Set<String> receiptRunIds,
  required Set<String> healthAttemptIds,
  required Set<String> sessionAttemptIdsOfReceipts,
  required String runId,
  required String attemptId,
  int distinctUsers = 1,
}) {
  final wl = workLogRunIds.contains(runId);
  final rc = receiptRunIds.contains(runId);
  final he = healthAttemptIds.contains(attemptId);
  final linked = sessionAttemptIdsOfReceipts.contains(attemptId);
  if (!wl && !rc && !he && !linked) return 'missing';
  if (wl && rc && he && linked && distinctUsers == 1) return 'matched';
  return 'mismatch';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late CommunityStore store;
  final events = <String>[]; // 'begin:<n>', 'finish:<n>:<code>', 'runtime'
  final begins = <Map<String, dynamic>>[];
  final finishes = <Map<String, dynamic>>[];
  // Runs inside the native channel call (the real await boundary of the
  // uploader); lets a test change state exactly while a call is in flight.
  Future<void> Function(String method, Map<String, dynamic> args)? channelHook;
  Object? Function(String method, Map<String, dynamic> args)? channelFault;

  Map<String, Object?> ctx() => {
        'contributor_fingerprint': 'fp1',
        'connection_id': 'c1',
        'writer_epoch': 7,
        'dataset_key': 'd1',
        'consent_grant_id': 'g1',
        'policy_version': 'p1',
        'consent_text_sha256': 's1',
        'source_app': 'safetyreport-mobile',
        'source_mode': 'standalone',
      };

  Map<String, Object?> session({String? connectedAt, String user = 'owner-1'}) =>
      {
        'v': 1,
        'access_token': 't',
        'refresh_token': 'r',
        'expires_at': (DateTime.now().millisecondsSinceEpoch ~/ 1000) + 3600,
        'user_id': user,
        'display_name': 't',
        'has_email': false,
        'connected_at': connectedAt,
        'state': 'active',
      };

  void setSession({String? connectedAt, String user = 'owner-1'}) {
    FlutterSecureStorage.setMockInitialValues({
      'community_session_v1':
          jsonEncode(session(connectedAt: connectedAt, user: user)),
    });
  }

  setUp(() async {
    sqfliteFfiInit();
    SharedPreferences.setMockInitialValues({'secureStorageV11Initialized': true});
    setSession(connectedAt: '2026-11-01T00:00:00.000Z');
    begins.clear();
    finishes.clear();
    events.clear();
    channelHook = null;
    channelFault = null;
    WorkLog.enabledForTest = true;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(WorkLog.channel, (call) async {
      if (call.method == 'workLogBegin' || call.method == 'workLogFinish') {
        final a = Map<String, dynamic>.from(call.arguments as Map);
        final fault = channelFault?.call(call.method, a);
        if (fault is Exception) throw fault;
        if (fault == 'lost') {
          // response lost after the native side accepted the call
          if (call.method == 'workLogBegin') begins.add(a);
          await channelHook?.call(call.method, a);
          return null;
        }
      }
      if (call.method == 'workLogBegin') {
        final args = Map<String, dynamic>.from(call.arguments as Map);
        begins.add(args);
        await channelHook?.call(call.method, args);
        final n = begins.length;
        events.add('begin:$n');
        final corr = args['correlation_run_id'] as String?;
        return {
          'execution_id': '11111111-1111-4111-8111-111111111111:$n',
          'wire_run_id':
              corr ?? '00000000-0000-4000-8000-${n.toString().padLeft(12, '0')}',
          'correlation_run_id': corr,
          'stream_epoch': '22222222-2222-4222-8222-222222222222',
          'start_seq': n,
        };
      }
      if (call.method == 'workLogFinish') {
        final args = Map<String, dynamic>.from(call.arguments as Map);
        finishes.add(args);
        await channelHook?.call(call.method, args);
        final n = (args['execution_id'] as String).split(':').last;
        events.add('finish:$n:${args['result_code']}');
      }
      return null;
    });
    dir = await Directory.systemTemp.createTemp('m4c-wiring-');
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope', 
        path: '${dir.path}/community.db', factory: databaseFactoryFfi);
    await store.setContext(ctx());
    await store.setMeta('local_dataset_id', 'local-1');
    CommunityUploader.stagingBranchForTest = true;
  });

  tearDown(() async {
    CommunityUploader.stagingBranchForTest = null;
    CommunityUploader.v3RuntimeUploadForTest = null;
    CommunityUploader.fetchV3AdvertisementForTest = null;
    WorkLog.enabledForTest = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(WorkLog.channel, null);
    final path = store.path;
    await store.db.close();
    await CommunityStore.closeForTest(path);
    await dir.delete(recursive: true);
  });

  CommunityUploader uploader({_Gate? gate}) => CommunityUploader(sharing: AllowedSharing(),
        gate: gate ?? _Gate(),
        tokens: _Tokens(),
        appMode: () async => AppMode.standalone,
        supabaseUrl: 'https://example.supabase.co',
        publishableKey: 'k',
        clientVersion: '2.7.0',
        httpClient: null,
        openStore: () async => store,
        random: Random(1),
      );

  Map<String, int> sentOutcome() => {
        'sent': 2,
        'acked': 2,
        'blocked': 0,
        'waiting': 0,
        'published': 2,
        'not_public': 0,
      };

  Future<String> keyedId() =>
      resolveUploadRunId(store: store, context: ctx(), owner: 'owner-1');

  test('unexpected upload failure stores the original code and emits a safe location', () async {
    final lines = <String>[];
    RuntimeDiagnostics.sink = lines.add;
    addTearDown(() => RuntimeDiagnostics.sink = null);
    CommunityUploader.v3RuntimeUploadForTest = (_, _, _, _, _) async {
      Error.throwWithStackTrace(
        StateError('private-account-canary'),
        StackTrace.fromString(
          '#0      upload (package:safetyreport/community/v3/app_runtime.dart:55:3)',
        ),
      );
    };
    final result = await uploader().requestCommunityUpload('recovery');
    expect(result.result, 'failed');
    expect(result.errorCode, 'StateError');
    expect(await store.leaseRow('upload'), isNull);
    final runs = await store.db.query('upload_runs', where: "result='failed'");
    expect(runs.single['error_code'], 'StateError');
    final record = lines
        .map((line) => jsonDecode(line.substring('SR_U2 '.length)) as Map)
        .singleWhere((record) => record['event'] == 'failureLocation');
    expect(record, containsPair('stage', 'upload'));
    expect(record, containsPair('error_type', 'StateError'));
    expect(record, containsPair('file', 'app_runtime.dart'));
    expect(record, containsPair('line', 55));
    expect(record['run'], isA<int>());
    expect(lines.join(), isNot(contains('private-account-canary')));
  });

  test('expired in-unit sharing check yields for a fresh normal upload', () async {
    var runs = 0;
    CommunityUploader.v3RuntimeUploadForTest = (_, _, _, _, _) async {
      if (++runs == 1) throw const AuthFreshSharingRequired();
      return sentOutcome();
    };
    final delivery = uploader();
    final yielded = await delivery.requestCommunityUpload('realtime');
    expect((yielded.result, yielded.errorCode), (
      'more_pending',
      'fresh_status_required',
    ));
    expect(await store.leaseRow('upload'), isNull);
    expect(finishes.last['result_code'], 'deferred');
    expect((await delivery.requestCommunityUpload('recovery')).result, 'sent');
    expect(runs, 2);
  });

  test('ownership uncertainty is displayed separately from storage and retry', () async {
    final key = 'v3_status:${ctx()['contributor_fingerprint']}';
    const previous = '2026-10-01T00:00:00.000Z';
    await store.setMeta(key, jsonEncode({
      'context': ctx(), 'counts': sentOutcome(), 'acked_at': previous,
    }));
    CommunityUploader.v3RuntimeUploadForTest = (_, _, _, _, _) async => {
      'sent': 0, 'acked': 0, 'blocked': 0, 'waiting': 0,
      'published': 0, 'not_public': 0, 'ownership_unconfirmed': 1,
    };
    final result = await uploader().requestCommunityUpload('manual');
    expect(result.result, 'ownership_unconfirmed');
    expect(result.counts['ownership_unconfirmed'], 1);
    expect(result.counts['sent'], 0);
    expect(result.counts['acked'], 0);
    expect(result.counts['receipt_waiting'], 0);
    expect(uploadRunMessage(result), '저장 여부 확인 필요');
    final status = jsonDecode((await store.meta(key))!) as Map;
    expect(status['acked_at'], previous);
    expect(status['next_retry_at'], isNull);
  });

  test('receipt-less superseded run preserves last saved time and displays its disposition', () async {
    final key = 'v3_status:${ctx()['contributor_fingerprint']}';
    const previous = '2026-10-01T00:00:00.000Z';
    await store.setMeta(key, jsonEncode({
      'context': ctx(), 'counts': sentOutcome(), 'acked_at': previous,
    }));
    CommunityUploader.v3RuntimeUploadForTest = (_, _, _, _, _) async => {
      'sent': 0, 'acked': 0, 'blocked': 0, 'waiting': 0,
      'published': 0, 'not_public': 0, 'superseded': 1,
    };
    final result = await uploader().requestCommunityUpload('manual');
    expect(result.result, 'server_superseded');
    expect(result.counts['sent'], 0);
    expect(result.counts['acked'], 0);
    expect(result.counts['published'], 0);
    expect(result.counts['receipt_waiting'], 0);
    expect(uploadRunMessage(result), '서버에 더 최신 자료가 있어 이 전송은 건너뛰었어요');
    final status = jsonDecode((await store.meta(key))!) as Map;
    expect(status['acked_at'], previous);
    expect(status['next_retry_at'], isNull);
    final run = (await store.db.query('upload_runs', where: 'run_id=?', whereArgs: [result.runId])).single;
    expect(run['result'], 'no_change');
    expect((jsonDecode(run['counts_json'] as String) as Map)['superseded'], 1);
  });

  test('MW2·MW3 normal v3 run: preflight→checkpoint, keyed begin before runtime',
      () async {
    final k = await keyedId();
    String? runtimeRunId;
    UploadRunSnapshot? runtimeScope;
    CommunityUploader.v3RuntimeUploadForTest =
        (c, trigger, lease, fixedRunId, scope) async {
      events.add('runtime');
      runtimeRunId = fixedRunId;
      runtimeScope = scope;
      return sentOutcome();
    };
    final r = await uploader().requestCommunityUpload('manual');
    expect(r.result, 'sent');
    expect(r.runId, k);
    expect(r.runIdKeyed, isTrue);
    // 순서: P begin → P checkpoint → K begin → runtime(세션·ingest) → K finish
    expect(events, [
      'begin:1',
      'finish:1:checkpoint',
      'begin:2',
      'runtime',
      'finish:2:completed',
    ]);
    // P는 상관 없음, K는 고정 snapshot.runId 하나.
    expect(begins[0]['correlation_run_id'], isNull);
    expect(begins[1]['correlation_run_id'], k);
    expect(begins[1]['owner_user_id'], 'owner-1');
    expect(runtimeRunId, k);
    expect(runtimeScope?.runId, k);
    // P의 checkpoint는 counts 0, K만 전송수를 가진다 (MW4).
    expect(finishes[0]['counts'], {
      'attempted': 0,
      'succeeded': 0,
      'failed': 0,
      'waiting': 0,
    });
    expect((finishes[1]['counts'] as Map)['attempted'], greaterThan(0));
    expect(finishes, hasLength(2));
  });

  test('MW6 join oracle: matched only with the exact K + attempt pair',
      () async {
    final k = await keyedId();
    CommunityUploader.v3RuntimeUploadForTest =
        (c, t, l, fixedRunId, s) async => sentOutcome();
    await uploader().requestCommunityUpload('manual');
    final wireOfKeyed = begins[1]['correlation_run_id'] as String;
    final wirePreflight = '00000000-0000-4000-8000-000000000001';
    const attempt = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
    // health 쪽 키: v3 lane이 세션 attempt를 prefs bridge로 게시하고 health가
    // 같은 값을 읽는다(M1b). 이 값이 서버의 session.attempt_id와 같아야 한다.
    await publishV3Correlation(
        owner: 'owner-1', runId: k, attemptId: attempt, sessionId: 'sess-1');
    final prefs = await SharedPreferences.getInstance();
    expect(
        healthAttemptIdFromCorr(prefs.getString(v3CorrelationPrefsKey('owner-1'))),
        attempt);
    // 서버가 받는 행: work_log row.run_id(K, preflight wire), envelope/receipt run_id(K),
    // health.attempt_id = 세션 attempt (M1b publishV3Correlation).
    String join({
      Set<String>? wl,
      Set<String>? rc,
      String run = '',
      String att = attempt,
      Set<String>? he,
      Set<String>? sess,
      int users = 1,
    }) =>
        joinState(
          workLogRunIds: wl ?? {wireOfKeyed, wirePreflight},
          receiptRunIds: rc ?? {k},
          healthAttemptIds: he ?? {attempt},
          sessionAttemptIdsOfReceipts: sess ?? {attempt},
          runId: run.isEmpty ? k : run,
          attemptId: att,
          distinctUsers: users,
        );
    expect(wireOfKeyed, k, reason: 'work_log wire run_id must be K');
    expect(join(), 'matched');
    // 음성: preflight wire id(상관 없음)만으로는 matched 아님.
    expect(join(run: wirePreflight), isNot('matched'));
    expect(join(wl: {wirePreflight}), isNot('matched'));
    // K 불일치 / attempt 불일치 / 다른 사용자.
    expect(join(rc: {'11111111-1111-4111-8111-111111111111'}), 'mismatch');
    expect(join(sess: {'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb'}), 'mismatch');
    expect(join(users: 2), 'mismatch');
    expect(
        join(
            wl: {},
            rc: {},
            he: {},
            sess: {}),
        'missing');
  });

  group('early failures (정책)', () {
    test('gate blocked: preflight only, no keyed, no runtime', () async {
      var runtime = 0;
      CommunityUploader.v3RuntimeUploadForTest =
          (c, t, l, i, s) async { runtime++; return sentOutcome(); };
      final r = await uploader(gate: _Gate(fresh: false))
          .requestCommunityUpload('manual');
      expect(r.result, isNot('sent'));
      expect(begins, hasLength(1));
      expect(begins.single['correlation_run_id'], isNull);
      expect(finishes, hasLength(1));
      expect(finishes.single['result_code'], 'deferred');
      expect(runtime, 0);
    });

    test('no login session: snapshot impossible → preflight only (R4)',
        () async {
      FlutterSecureStorage.setMockInitialValues({});
      CommunityUploader.v3RuntimeUploadForTest =
          (c, t, l, i, s) async => sentOutcome();
      await uploader().requestCommunityUpload('manual');
      expect(begins, hasLength(1));
      expect(begins.single['correlation_run_id'], isNull);
      expect(finishes, hasLength(1));
      // checkpoint가 아니라 실행 결과로 닫는다 — keyed로 위장하지 않음.
      expect(finishes.single['result_code'], isNot('checkpoint'));
    });

    test('v2 (legacy) branch: single uncorrelated row (R4)', () async {
      CommunityUploader.stagingBranchForTest = false;
      await uploader().requestCommunityUpload('manual');
      expect(begins.every((b) => b['correlation_run_id'] == null), isTrue);
      expect(begins, hasLength(1));
      expect(finishes, hasLength(1));
    });

    test('login epoch changes before keyed begin → no K, context_mismatch (R6)',
        () async {
      // 광고 조회(진입 fence 이전)에서 같은 user의 로그인 epoch만 바꾼다.
      CommunityUploader.stagingBranchForTest = null;
      CommunityUploader.fetchV3AdvertisementForTest = (c) async {
        setSession(connectedAt: '2026-11-02T00:00:00.000Z');
        return {
          'ingest': {'contracts': [3]},
        };
      };
      var runtime = 0;
      CommunityUploader.v3RuntimeUploadForTest =
          (c, t, l, i, s) async { runtime++; return sentOutcome(); };
      final r = await uploader().requestCommunityUpload('manual');
      expect(r.result, 'blocked_gate');
      expect(r.errorCode, 'context_mismatch');
      expect(runtime, 0);
      expect(begins, hasLength(1));
      expect(begins.single['correlation_run_id'], isNull);
      expect(finishes.single['result_code'], 'deferred');
    });

    test('session/attestation failure after keyed begin → K closed, never completed',
        () async {
      CommunityUploader.v3RuntimeUploadForTest =
          (c, t, l, i, s) async => throw StateError('attestation failed');
      final r = await uploader().requestCommunityUpload('manual');
      expect(r.result, 'failed');
      expect(begins, hasLength(2));
      expect(begins[1]['correlation_run_id'], isNotNull);
      expect(events, [
        'begin:1',
        'finish:1:checkpoint',
        'begin:2',
        'finish:2:request_failed',
      ]);
      final counts = finishes[1]['counts'] as Map;
      expect(counts['failed'], 1);
      // 서버에는 영수증이 없으므로 join은 matched가 될 수 없다(unknown 정책).
      expect(
          joinState(
              workLogRunIds: {begins[1]['correlation_run_id'] as String},
              receiptRunIds: {},
              healthAttemptIds: {},
              sessionAttemptIdsOfReceipts: {},
              runId: begins[1]['correlation_run_id'] as String,
              attemptId: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'),
          isNot('matched'));
    });

    test('busy lease: no work_log row at all (MW1)', () async {
      final k = await keyedId();
      expect(
          await store.acquireLease(
              'upload', 'run:$k:other', const Duration(minutes: 5)),
          isTrue);
      final r = await uploader().requestCommunityUpload('manual');
      expect(r.result, 'busy_other_run');
      expect(begins, isEmpty);
      expect(finishes, isEmpty);
    });
  });

  group('checkpoint/begin await boundaries (P2-A)', () {
    var runtime = 0;
    setUp(() {
      runtime = 0;
      CommunityUploader.v3RuntimeUploadForTest =
          (c, t, l, i, s) async { runtime++; return sentOutcome(); };
    });

    bool isCheckpoint(String m, Map<String, dynamic> a) =>
        m == 'workLogFinish' && a['result_code'] == 'checkpoint';

    test('same owner re-login while the checkpoint is being finished → no K, no runtime',
        () async {
      channelHook = (m, a) async {
        if (isCheckpoint(m, a)) {
          setSession(connectedAt: '2026-11-03T00:00:00.000Z'); // A/e2
        }
      };
      final r = await uploader().requestCommunityUpload('manual');
      expect(r.result, 'blocked_gate');
      expect(r.errorCode, 'context_mismatch');
      expect(runtime, 0);
      expect(begins, hasLength(1)); // preflight only; keyed native begin never called
      expect(begins.single['correlation_run_id'], isNull);
      expect(finishes, hasLength(1)); // the already-closed checkpoint, untouched
      expect(finishes.single['result_code'], 'checkpoint');
    });

    test('local_dataset_id rotates while the checkpoint is being finished → old K never starts',
        () async {
      channelHook = (m, a) async {
        if (isCheckpoint(m, a)) {
          await store.setMeta('local_dataset_id', 'local-ROTATED');
        }
      };
      final r = await uploader().requestCommunityUpload('manual');
      expect(r.result, 'blocked_gate');
      expect(r.errorCode, 'context_mismatch');
      expect(runtime, 0);
      expect(begins.where((b) => b['correlation_run_id'] != null), isEmpty);
    });

    test('upload lease lost while the checkpoint is being finished → no K',
        () async {
      channelHook = (m, a) async {
        if (isCheckpoint(m, a)) {
          await store.db.update('leases', {
            'owner': 'someone-else',
            'until': DateTime.now()
                .toUtc()
                .add(const Duration(hours: 1))
                .toIso8601String(),
          }, where: "name='upload'");
        }
      };
      final r = await uploader().requestCommunityUpload('manual');
      expect(r.errorCode, 'context_mismatch');
      expect(runtime, 0);
      expect(begins.where((b) => b['correlation_run_id'] != null), isEmpty);
    });

    test('re-login while the keyed native begin is in flight → accepted K closed once as deferred, no runtime',
        () async {
      channelHook = (m, a) async {
        if (m == 'workLogBegin' && a['correlation_run_id'] != null) {
          setSession(connectedAt: '2026-11-03T00:00:00.000Z');
        }
      };
      final r = await uploader().requestCommunityUpload('manual');
      expect(r.errorCode, 'context_mismatch');
      expect(runtime, 0);
      final keyedFinish = finishes.where((f) => f['result_code'] == 'deferred');
      expect(keyedFinish, hasLength(1));
      expect(finishes, hasLength(2)); // checkpoint + that deferred
    });

    test('control: a general native writer failure (identity/scope intact) does not stop the upload',
        () async {
      channelFault = (m, a) => (m == 'workLogBegin' && a['correlation_run_id'] != null)
          ? Exception('native writer down')
          : null;
      final r = await uploader().requestCommunityUpload('manual');
      expect(r.result, 'sent');
      expect(runtime, 1);
      expect(begins.where((b) => b['correlation_run_id'] != null), isEmpty);
    });

    test('control: a lost keyed begin response (identity/scope intact) does not stop the upload',
        () async {
      channelFault = (m, a) =>
          (m == 'workLogBegin' && a['correlation_run_id'] != null) ? 'lost' : null;
      final r = await uploader().requestCommunityUpload('manual');
      expect(r.result, 'sent');
      expect(runtime, 1);
      // the native side did get the keyed begin once; it is never retried
      expect(begins.where((b) => b['correlation_run_id'] != null), hasLength(1));
    });
  });

  test('two runs for the same K get separate handles, one finish each',
      () async {
    final k = await keyedId();
    CommunityUploader.v3RuntimeUploadForTest =
        (c, t, l, i, s) async => sentOutcome();
    await uploader().requestCommunityUpload('manual');
    await uploader().requestCommunityUpload('manual');
    final keyedBegins =
        begins.where((b) => b['correlation_run_id'] == k).toList();
    expect(keyedBegins, hasLength(2));
    expect(finishes, hasLength(4));
    final ids = finishes.map((f) => f['execution_id']).toSet();
    expect(ids, hasLength(4));
  });
}
