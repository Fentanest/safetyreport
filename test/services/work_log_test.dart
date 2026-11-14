import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/work_log.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const owner = '11111111-1111-4111-8111-111111111111';
  const key = '22222222-2222-4222-8222-222222222222';
  const wire = '33333333-3333-4333-8333-333333333333';
  const execution = '44444444-4444-4444-8444-444444444444:1';
  const stream = '55555555-5555-4555-8555-555555555555';
  final calls = <MethodCall>[];
  Object? beginReply;
  bool failBegin = false, failFinish = false;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    calls.clear();
    WorkLog.resetDiagnosticsForTest();
    SharingScope.resetForTest();
    WorkLog.enabledForTest = true;
    failBegin = failFinish = false;
    beginReply = <String, Object?>{
      'execution_id': execution,
      'wire_run_id': wire,
      'correlation_run_id': null,
      'stream_epoch': stream,
      'start_seq': 1,
    };
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(WorkLog.channel, (call) async {
          calls.add(call);
          if (call.method == 'workLogBegin') {
            if (failBegin) {
              throw PlatformException(code: 'work_log_unavailable');
            }
            return beginReply;
          }
          if (call.method == 'workLogFinish' && failFinish) {
            throw PlatformException(code: 'work_log_unavailable');
          }
          if (call.method == 'scheduleWork') return {'registered': true};
          return null;
        });
  });
  tearDown(() {
    WorkLog.resetDiagnosticsForTest();
    SharingScope.resetForTest();
    WorkLog.enabledForTest = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(WorkLog.channel, null);
  });
  Map finishArgs() =>
      calls.lastWhere((c) => c.method == 'workLogFinish').arguments as Map;

  Future<WorkLogCorrelation> login({
    String user = owner,
    String? connected,
  }) async {
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.secureStorageV11Initialized: true,
    });
    FlutterSecureStorage.setMockInitialValues({
      'community_session_v1': jsonEncode({
        'v': 1,
        'access_token': 'synthetic',
        'refresh_token': 'synthetic',
        'expires_at': 2000000000,
        'user_id': user,
        'display_name': 'fixture',
        'has_email': false,
        'connected_at': connected,
        'state': 'active',
      }),
    });
    final identity = (await CommunityAuthService.instance.workLogIdentity())!;
    return WorkLogCorrelation(
      runId: key,
      owner: identity.owner,
      loginEpoch: identity.loginEpoch,
    );
  }

  test(
    'delivery keeps its nested records and never schedules itself',
    () async {
      await WorkLog.duringDelivery(
        () => WorkLog.track(
          WorkCategory.schedule,
          WorkStage.schedule,
          () async => true,
        ),
      );
      expect(calls.where((c) => c.method == 'workLogBegin'), hasLength(1));
      expect(calls.where((c) => c.method == 'workLogFinish'), hasLength(1));
      expect(calls.where((c) => c.method == 'scheduleWork'), isEmpty);
      await WorkLog.wake();
      expect(calls.where((c) => c.method == 'scheduleWork'), isEmpty);
      expect(
        WorkLog.diagnosticsScheduling.value.state,
        DiagnosticsSchedulingState.unbound,
      );
      final sharing = SharingStatusService(
        serverCheck: () async => SharingServerDecision.allowed,
      );
      await sharing.markSharingSelected();
      SharingScope.install(sharing);
      await WorkLog.bindSharingDiagnostics(sharing);
      final scheduled =
          calls.lastWhere((c) => c.method == 'scheduleWork').arguments as Map;
      expect(scheduled['delay_ms'], diagnosticsInterval.inMilliseconds);
    },
  );
  test(
    'existing uncorrelated begin returns accepted native handle and finishes E',
    () async {
      final run = await WorkLog.begin(WorkCategory.sync, WorkStage.prepareRaw);
      expect(run.executionId, execution);
      expect(run.wireRunId, wire);
      expect(run.correlationRunId, isNull);
      // ignore: deprecated_member_use_from_same_package
      expect(run.id, execution);
      expect(calls.single.arguments, {
        'local_api_version': 2,
        'owner_user_id': null,
        'login_epoch': 'unbound',
        'correlation_run_id': null,
        'category': 'sync',
        'stage': 'prepare_raw',
      });
      await run.finish(WorkResult.checkpoint);
      await run.finish(WorkResult.failed);
      final finish = calls.where((c) => c.method == 'workLogFinish').single;
      expect(finish.arguments, {
        'local_api_version': 2,
        'execution_id': execution,
        'result_code': 'checkpoint',
        'counts': {'attempted': 0, 'succeeded': 0, 'failed': 0, 'waiting': 0},
      });
    },
  );
  test(
    'correlation carries pinned owner epoch and K while finish stays E',
    () async {
      final corr = await login();
      beginReply = {
        ...beginReply as Map,
        'wire_run_id': key,
        'correlation_run_id': key,
      };
      final run = await WorkLog.begin(
        WorkCategory.upload,
        WorkStage.upload,
        correlation: corr,
      );
      expect(run.executionId, execution);
      expect(run.correlationRunId, key);
      expect(run.wireRunId, key);
      expect((calls.single.arguments as Map)['login_epoch'], corr.loginEpoch);
      expect((calls.single.arguments as Map)['correlation_run_id'], key);
      await login(user: '66666666-6666-4666-8666-666666666666');
      await run.finish(WorkResult.completed);
      expect(finishArgs()['execution_id'], execution);
      expect(finishArgs().containsKey('run_id'), isFalse);
    },
  );
  test(
    'owner and same-owner epoch replacement reject stale correlation before native begin',
    () async {
      final old = await login();
      await login(connected: '2026-11-01T00:00:00.000Z');
      expect(
        (await WorkLog.begin(
          WorkCategory.upload,
          WorkStage.upload,
          correlation: old,
        )).executionId,
        isNull,
      );
      await login(user: '66666666-6666-4666-8666-666666666666');
      expect(
        (await WorkLog.begin(
          WorkCategory.upload,
          WorkStage.upload,
          correlation: old,
        )).executionId,
        isNull,
      );
      expect(calls, isEmpty);
      expect(
        (await SharedPreferences.getInstance()).containsKey(
          'work_log_writer_failure',
        ),
        isTrue,
      );
    },
  );
  for (final bad in <Object?>[
    null,
    {'run_id': key},
    {
      'execution_id': key,
      'wire_run_id': key,
      'correlation_run_id': null,
      'stream_epoch': stream,
      'start_seq': 1,
    },
    {
      'execution_id': execution,
      'wire_run_id': 'unknown',
      'correlation_run_id': null,
      'stream_epoch': stream,
      'start_seq': 1,
    },
    {
      'execution_id': execution,
      'wire_run_id': wire,
      'correlation_run_id': key,
      'stream_epoch': stream,
      'start_seq': 1,
    },
  ]) {
    test('mixed or malformed native response stays inert: $bad', () async {
      beginReply = bad;
      final run = await WorkLog.begin(WorkCategory.upload, WorkStage.upload);
      expect(run.executionId, isNull);
      await run.finish(WorkResult.completed);
      expect(calls.where((c) => c.method == 'workLogBegin'), hasLength(1));
      expect(calls.where((c) => c.method == 'workLogFinish'), isEmpty);
      expect(
        (await SharedPreferences.getInstance()).containsKey(
          'work_log_writer_failure',
        ),
        isTrue,
      );
    });
  }
  test('track preserves callbacks and returns action value', () async {
    final value = await WorkLog.track(
      WorkCategory.upload,
      WorkStage.upload,
      () async => 7,
      result: (_) => WorkResult.deferred,
      counts: (_) => const WorkCounts(attempted: 3, waiting: 3),
    );
    expect(value, 7);
    expect(finishArgs()['result_code'], 'deferred');
    expect(finishArgs()['counts'], {
      'attempted': 3,
      'succeeded': 0,
      'failed': 0,
      'waiting': 3,
    });
  });
  test(
    'writer failure and lost response do not retry begin or replace successful action',
    () async {
      failBegin = true;
      expect(
        await WorkLog.track(
          WorkCategory.upload,
          WorkStage.upload,
          () async => 'sent',
        ),
        'sent',
      );
      expect(calls, hasLength(1));
      expect(calls.single.method, 'workLogBegin');
    },
  );
  test('finish failure does not replace action result', () async {
    failFinish = true;
    expect(
      await WorkLog.track(
        WorkCategory.upload,
        WorkStage.upload,
        () async => 'sent',
      ),
      'sent',
    );
    expect(calls.where((c) => c.method == 'workLogFinish'), hasLength(1));
    expect(
      (await SharedPreferences.getInstance()).containsKey(
        'work_log_writer_failure',
      ),
      isTrue,
    );
  });
  test(
    'action failure survives writer failure and finally finishes once',
    () async {
      failFinish = true;
      final original = StateError('synthetic');
      await expectLater(
        WorkLog.track<int>(
          WorkCategory.upload,
          WorkStage.upload,
          () async => throw original,
        ),
        throwsA(same(original)),
      );
      expect(finishArgs()['result_code'], 'request_failed');
    },
  );
  test('disabled logger leaves legacy track action working', () async {
    WorkLog.enabledForTest = false;
    expect(
      await WorkLog.track(
        WorkCategory.sync,
        WorkStage.prepareRaw,
        () async => 3,
      ),
      3,
    );
    expect(calls, isEmpty);
  });
  test('correlated track forwards API and preserves supplied counts', () async {
    final corr = await login();
    beginReply = {
      ...beginReply as Map,
      'wire_run_id': key,
      'correlation_run_id': key,
    };
    expect(
      await WorkLog.track(
        WorkCategory.upload,
        WorkStage.upload,
        () async => true,
        correlation: corr,
      ),
      isTrue,
    );
    expect((calls.first.arguments as Map)['correlation_run_id'], key);
    expect(finishArgs()['execution_id'], execution);
  });
}
