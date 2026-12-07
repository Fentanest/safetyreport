import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/capture/community_capture.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart'
    show AuthFenceWait;
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/community/upload/community_uploader.dart';
import 'package:safetyreport/community/upload/upload_background.dart'
    show HeadlessUploadBusy;
import 'package:safetyreport/community/upload/upload_controller.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'sharing_fixture.dart';
import 'uploader_test.dart'
    show FakeGate, FakeTokens, ackFor, adapter, closeStore, kNs, openStore;

const _token = 'private-token-canary';
const _account = 'private-account-canary';
const _report = 'SPP-2611-9023456';
const _reportId = 'private-report-id';
const _path = '/private/app/upload-state';
const _url = 'https://example.supabase.co';
const _requestId = '4017c8e7-4b1e-47be-ae96-b84914faed91';

class _UnknownGate extends FakeGate {
  @override
  String? get blockedState => 'manifest_$_account';
}

class _BlockingSharing extends AllowedSharing {
  final pending = Completer<SharingStatus>();

  @override
  Future<SharingStatus> check() => pending.future;
}

/// Fresh entry is allowed, but the sharing check itself hits a live upload
/// lease owned by another run (the segment hand-off race).
class _ThrowingCheckSharing extends SharingStatusService {
  _ThrowingCheckSharing(this.error)
    : super(uploadFreshness: (_, _) async => SharingServerDecision.allowed);

  final Object error;

  @override
  Future<SharingStatus> check() async => throw error;

  @override
  Future<bool> mayQueryServer() async => true;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late CommunityStore store;
  late DateTime now;
  late List<String> lines;
  late List<Map<String, Object?>> records;
  late CommunityUploadController controller;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    store = await openStore();
    now = DateTime.utc(2026, 11, 29, 13);
    lines = [];
    records = [];
    RuntimeDiagnostics.resetUploadStallsForTest();
    RuntimeDiagnostics.sink = (line) {
      lines.add(line);
      records.add(
        (jsonDecode(line.substring('SR_U2 '.length)) as Map)
            .cast<String, Object?>(),
      );
    };
    controller = CommunityUploadController(now: () => now);
    addTearDown(() async {
      controller.stop();
      await controller.idle();
      RuntimeDiagnostics.sink = null;
      await closeStore(store);
    });
  });

  CommunityUploader uploader({
    Future<CommunityStore> Function()? storeForUpload,
    Future<AppMode> Function()? appMode,
    http.Client? client,
    FakeGate? gate,
    SharingStatusService? sharing,
  }) => CommunityUploader(
    sharing: sharing ?? AllowedSharing(),
    gate: gate ?? FakeGate(),
    tokens: FakeTokens()..token = _token,
    appMode: appMode ?? () async => AppMode.standalone,
    supabaseUrl: _url,
    publishableKey: 'sb_publishable_test',
    clientVersion: '1.3.5',
    httpClient: client ?? MockClient((_) async => fail('unexpected HTTP')),
    openStore: storeForUpload ?? () async => store,
    now: () => now,
    random: Random(1),
  );

  Map<String, Object?> summary(
    String outcome,
    String reason, {
    String trigger = 'recovery',
    String? failedStep,
    String? middleEvent,
    int runIndex = 0,
    bool sampledStep = true,
    DateTime? lastProgressAt,
  }) {
    final starts = records
        .where((r) => r['event'] == 'uploadRun' && r['stage'] == 'start')
        .toList();
    final start = starts[runIndex];
    final id = start['upload_run'];
    expect(id, isA<int>());
    final run = records.where((r) => r['upload_run'] == id).toList();
    expect(run.first, same(start));
    expect(run.where((r) => r['event'] == 'uploadRun'), hasLength(2));
    expect(run.any((r) => r['event'] == 'uploadStep'), sampledStep);
    if (middleEvent != null) {
      expect(run.any((r) => r['event'] == middleEvent), isTrue);
    }
    final end = run.last;
    expect(end, {
      'v': 1,
      'pid': start['pid'],
      'source': start['source'],
      'seq': end['seq'],
      'event': 'uploadRun',
      'stage': 'ended',
      'upload_run': id,
      'trigger': trigger,
      'outcome': outcome,
      'reason': reason,
      'failed_step': ?failedStep,
      'last_completed': end['last_completed'],
      'last_progress_at': (lastProgressAt ?? now).toUtc().toIso8601String(),
    });
    expect(start['trigger'], trigger);
    expect(DateTime.parse(start['last_progress_at'] as String).isUtc, isTrue);
    expect(end['last_completed'], isA<String>());
    return end;
  }

  void expectPrivateValuesAbsent() {
    for (final canary in [
      _token,
      _account,
      _report,
      _reportId,
      _path,
      _url,
      _requestId,
    ]) {
      expect(lines.join('\n'), isNot(contains(canary)));
    }
  }

  test(
    'a controller upload sends a report and logs one paired success',
    () async {
      final captured = await capture(
        {...adapter('수용'), 'report_number': _report},
        scope: await UploadScope.read(projectNamespace: kNs, store: store),
        sourceReportId: _reportId,
        trigger: 'realtime',
        store: store,
      );
      final eventId = captured.eventId!;
      await markPersonalSave(eventId, true, store: store);
      final startTime = now;
      final client = MockClient((request) async {
        expect(request.headers['authorization'], 'Bearer $_token');
        now = now.add(const Duration(seconds: 1));
        return http.Response(
          jsonEncode({
            'protocol': 1,
            'request_id': _requestId,
            'results': [ackFor(eventId, 'accepted')],
          }),
          200,
        );
      });
      final delivery = uploader(client: client);
      controller.stateChanges.addListener(() {
        if (controller.isRunning && records.isEmpty) controller.wake();
      });
      controller.start(() async => delivery, sharing: AllowedSharing());
      await controller.idle();

      final end = summary('succeeded', 'sent');
      expect(end['last_completed'], 'controllerNextDue');
      final rows = records.where((r) => r['event'] == 'uploadRun');
      expect(rows, hasLength(2));
      expect(rows.first['last_progress_at'], startTime.toIso8601String());
      expect(lines.join(), isNot(contains(eventId)));
      final serverRun = (await store.db.query('upload_runs')).single['run_id'];
      expect(lines.join(), isNot(contains(serverRun as String)));
      expectPrivateValuesAbsent();
    },
  );

  test(
    'a busy upload lease produces a waiting summary and correlated stall',
    () async {
      expect(
        await store.acquireLease(
          'upload',
          'test-owner',
          const Duration(minutes: 1),
        ),
        isTrue,
      );
      controller.start(() async => uploader(), sharing: AllowedSharing());
      await controller.idle();

      summary(
        'waiting',
        'busy_other_run',
        failedStep: 'preflight',
        middleEvent: 'uploadStall',
      );
      expect(controller.scheduledAt, now.add(const Duration(seconds: 5)));
    },
  );

  test(
    'a lease taken while the sharing check runs is waiting, not an exception',
    () async {
      final delivery = uploader(
        sharing: _ThrowingCheckSharing(
          HeadlessUploadBusy(now.add(const Duration(minutes: 1))),
        ),
      );
      final result = await delivery.drainFreshUpload('manual');
      expect(result.result, 'busy_other_run');
      expect(result.errorCode, 'busy_other_run');
      expect(result.runId, isEmpty);

      summary(
        'waiting',
        'busy_other_run',
        trigger: 'manual',
        failedStep: 'sharingCheck',
      );
      expect(
        records.where(
          (r) => r['event'] == 'uploadStall' && r['phase'] == 'sharingActive',
        ),
        isEmpty,
      );
    },
  );

  for (final code in ['db_unverified', 'scope_changed', 'driver_Coalesced']) {
    test('the $code fence keeps the exception classification', () async {
      final delivery = uploader(
        sharing: _ThrowingCheckSharing(AuthFenceWait(code)),
      );
      await expectLater(
        delivery.drainFreshUpload('manual'),
        throwsA(isA<AuthFenceWait>()),
      );
      summary(
        'exception',
        'auth_fence_wait',
        trigger: 'manual',
        failedStep: 'sharingCheck',
      );
    });
  }

  test('a client-mode uploader produces a rejected summary', () async {
    final delivery = uploader(appMode: () async => AppMode.server);
    controller.start(() async => delivery, sharing: AllowedSharing());
    await controller.idle();
    summary(
      'rejected',
      'client_mode',
      failedStep: 'preflight',
      middleEvent: 'uploadStall',
    );
  });

  test('a headless drain logs rejection during its freshness check', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(AppPrefsKeys.sharingSelected, true);
    final delivery = uploader(
      sharing: SharingStatusService(
        uploadFreshness: (maxAge, refresh) async {
          expect(maxAge, const Duration(seconds: 35));
          expect(refresh, isTrue);
          return SharingServerDecision.denied;
        },
      ),
    );
    final result = await delivery.drainFreshUpload(
      'manual',
      runSegment: (_) async => fail('Denied sharing admitted a segment'),
    );
    expect(result.result, 'blocked_gate');
    final end = summary(
      'rejected',
      'sharing_not_allowed',
      trigger: 'manual',
      failedStep: 'sharingActive',
      middleEvent: 'uploadStall',
    );
    expect(end['last_completed'], 'sharingCheck');
  });

  test(
    'a caught lease exception carries its phase and excludes private data',
    () async {
      final delivery = uploader(
        storeForUpload: () async {
          now = now.add(const Duration(seconds: 2));
          Error.throwWithStackTrace(
            TimeoutException(
              'account=$_account token=$_token report=$_report id=$_reportId run=$_requestId url=$_url path=$_path',
            ),
            StackTrace.fromString('#0 fixture (file://$_path:61:3)'),
          );
        },
      );
      controller.start(() async => delivery, sharing: AllowedSharing());
      await controller.idle();

      final end = summary(
        'exception',
        'timeout',
        failedStep: 'uploaderLease',
        middleEvent: 'failureLocation',
      );
      expect(
        records.singleWhere(
          (r) => r['event'] == 'uploadStall' && r['phase'] == 'preflight',
        )['upload_run'],
        end['upload_run'],
      );
      expectPrivateValuesAbsent();
    },
  );

  test(
    'a reused exception is attributed to the step that failed last',
    () async {
      const failure = FormatException('synthetic failure');
      final delivery = uploader(
        appMode: () async {
          await expectLater(
            RuntimeDiagnostics.uploadStep(
              UploadStep.authorityCurrent,
              () async => throw failure,
            ),
            throwsA(same(failure)),
          );
          return RuntimeDiagnostics.uploadStep(
            UploadStep.finalizeAck,
            () async => throw failure,
          );
        },
      );
      controller.start(() async => delivery, sharing: AllowedSharing());
      await controller.idle();

      summary(
        'exception',
        'format',
        failedStep: 'finalizeAck',
        middleEvent: 'failureLocation',
      );
    },
  );

  test('throwing a handled exception again uses the new throw site', () async {
    const failure = FormatException('synthetic failure');
    final delivery = uploader(
      appMode: () async {
        await expectLater(
          RuntimeDiagnostics.uploadStep(
            UploadStep.authorityCurrent,
            () async => throw failure,
          ),
          throwsA(same(failure)),
        );
        throw failure;
      },
    );
    final result = await delivery.requestCommunityUpload('manual');
    expect(result.result, 'failed');
    summary(
      'exception',
      'format',
      trigger: 'manual',
      failedStep: 'uploaderRun',
      middleEvent: 'failureLocation',
    );
  });

  test('stop snapshots the pending step and joins refer to its owner', () async {
    final inUpload = Completer<void>();
    final resume = Completer<AppMode>();
    final joined = Completer<void>();
    final capture = RuntimeDiagnostics.sink!;
    RuntimeDiagnostics.sink = (line) {
      capture(line);
      if (records.last['join'] == 'uploader' && !joined.isCompleted) {
        joined.complete();
      }
    };
    final delivery = uploader(
      appMode: () {
        if (!inUpload.isCompleted) inUpload.complete();
        return resume.future;
      },
    );
    controller.start(() async => delivery, sharing: AllowedSharing());
    await inUpload.future;

    final joinedAt = now;
    Future<UploadRunResult>? directJoin;
    try {
      controller.wake();
      directJoin = delivery.requestCommunityUpload('realtime');
      await joined.future;
      controller.stop();
      now = now.add(const Duration(seconds: 3));
    } finally {
      resume.complete(AppMode.standalone);
      await controller.idle();
    }
    final joinedResult = await directJoin;
    expect(
      joinedResult.result,
      'no_pending',
      reason:
          '${joinedResult.errorCode} '
          '${records.where((record) => record['event'] == 'failureLocation')}',
    );

    final end = summary(
      'interrupted',
      'stopped',
      failedStep: 'uploaderRun',
      middleEvent: 'uploadJoin',
    );
    final joins = records.where((r) => r['event'] == 'uploadJoin');
    expect(joins.map((r) => r['join']), ['controller', 'uploader']);
    expect(joins.map((r) => r['upload_run']), everyElement(end['upload_run']));
    final direct = summary(
      'succeeded',
      'no_pending',
      trigger: 'realtime',
      runIndex: 1,
      sampledStep: false,
      lastProgressAt: joinedAt,
    );
    expect(direct['last_completed'], 'sharingCheck');
    expect(direct['upload_run'] as int, greaterThan(end['upload_run'] as int));
  });

  test(
    'rewired readiness ends the first attempt and starts a new run',
    () async {
      final oldSharing = _BlockingSharing();
      final delivery = uploader();
      controller.start(() async => delivery, sharing: oldSharing);
      controller.start(() async => delivery, sharing: AllowedSharing());
      oldSharing.pending.complete(
        const SharingStatus(
          mayQueryServer: true,
          server: SharingServerDecision.allowed,
        ),
      );
      await controller.idle();

      final old = summary(
        'interrupted',
        'rewired',
        failedStep: 'sharingCheck',
        middleEvent: 'uploadJoin',
      );
      final next = records.last;
      expect(next['event'], 'uploadRun');
      expect(next['reason'], 'no_pending');
      expect(next['upload_run'] as int, greaterThan(old['upload_run'] as int));
    },
  );

  test(
    'direct upload closes unknown reason and trigger without referencing input',
    () async {
      final delivery = uploader(gate: _UnknownGate()..fresh = false);
      final result = await delivery.requestCommunityUpload(_account);
      expect(result.errorCode, 'manifest_$_account');
      summary(
        'waiting',
        'other',
        trigger: 'other',
        failedStep: 'preflight',
        middleEvent: 'uploadStall',
      );
      expect(records.where((r) => r['event'] == 'uploadRun'), hasLength(2));
      expectPrivateValuesAbsent();
    },
  );
}
