import 'package:safetyreport/services/native_work_scheduler.dart';
import 'package:safetyreport/community/ownership/admission.dart' show ownershipUploadKey;
import "package:shared_preferences/shared_preferences.dart";
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/community/capture/fine_estimate_resend.dart';
import '../optlink_sharing_fake.dart';
import 'package:safetyreport/community/capture/community_capture.dart'
    show personalCaptureCommitKey;
import 'package:safetyreport/community/capture/raw_ingest.dart'
    show compactRawEvent;
import 'package:safetyreport/community/v3/normal_backlog.dart';
import 'dart:async';
import 'package:safetyreport/community/upload/share_full_sync_job.dart';
import 'package:safetyreport/community/upload/share_job_progress.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/cloud_availability.dart';
import 'package:safetyreport/community/upload/upload_controller.dart';
import 'package:safetyreport/community/upload/community_uploader.dart';
import 'package:safetyreport/community/upload/upload_background.dart';
import 'package:safetyreport/community/upload/community_schedule.dart';
import 'package:safetyreport/community/upload_hooks.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:safetyreport/community/auth/auth_control_adapters.dart';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/community/auth/auth_control_sharing.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/gate/access_evidence.dart';
import 'package:safetyreport/community/gate/status_verification.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/gate/status_read_cache.dart';
import 'package:safetyreport/community/community_wiring.dart';
import 'package:safetyreport/community/ownership/send_coordinator.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/normal_writer.dart';
import 'package:safetyreport/community/v3/product_authority.dart';
import 'package:safetyreport/community/v3/run_identity.dart';
import 'package:safetyreport/services/db_optimize.dart';
import '../../support/auth_product_host_fixture.dart';
import '../../support/fixture_first_bind.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
// flutter_test supplies the stack_trace version used by the test runner.
// ignore: depend_on_referenced_packages
import 'package:stack_trace/stack_trace.dart' show Chain;
import 'package:community_attestation/community_attestation.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/v3/app_runtime.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/wire.dart' show v3HashForRequest;
import 'package:safetyreport/community/backfill_store.dart';
import 'package:safetyreport/community/community_store.dart'
    show CommunityStore, CommunityCreationReceipt, isoUtc;
import 'package:safetyreport/community/creation_scope_record.dart';
import 'package:safetyreport/community/community_assembly.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import '../../support/auth_product_restart_fixture.dart';
import 'package:safetyreport/community/raw_backfill.dart';
import 'package:safetyreport/community/raw_backfill_runtime.dart';
import 'package:safetyreport/community/upload/community_ingest_client.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/background_login_check.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/widgets/community_upload_panel.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import 'normal_source_fixture.dart';
import 'upload_test.dart' as wire;
import '../auth/auth_fence_fixture.dart';
import '../fake_account.dart';
import '../uploader_test.dart' as legacy;
import '../upload_panel_test.dart' show pumpPanel;
import '../ownership/common_status_test.dart' as ownership;
import '../ownership/support_summary_test.dart' as ownership_support;
import '../../support/capture_judge.dart';

class _Auth extends StubAuthService {
  @override
  Future<String?> sessionUserId() async => NormalSourceFixture.owner;
  @override
  Future<({String owner, String loginEpoch})?> workLogIdentity() async =>
      (owner: NormalSourceFixture.owner, loginEpoch: 'work-log-scope');
  @override
  Future<ExternalAuthSession?> externalAuthSession() async =>
      const ExternalAuthSession(
        ownerId: NormalSourceFixture.owner,
        loginInstance: 'original-login-instance',
        usable: true,
      );
}

class _GateAuth extends _Auth {
  _GateAuth(this.fingerprint);
  final String fingerprint;
  @override
  Future<String?> sessionFingerprint() async => fingerprint;
}

class _WakeTimer implements Timer {
  _WakeTimer(this._wake);
  final void Function() _wake;

  @override
  bool isActive = true;
  @override
  int tick = 0;
  @override
  void cancel() => isActive = false;

  void fire() {
    expect(isActive, isTrue);
    isActive = false;
    tick++;
    _wake();
  }
}

class _BackfillReceiptBackend extends RawBackfillRuntimeBackend {
  _BackfillReceiptBackend(NormalSourceFixture f)
    : super(
        f.store,
        () => true,
        slice: const Duration(minutes: 1),
        sharing: f.sharing,
        projectNamespaceOverride: f.scope.projectNamespace,
      );

  @override
  Future<bool> optimizationReady() async => true;
}

class _CloudAdmissions extends CloudAvailability {
  _CloudAdmissions(super.store, super.url, {super.now});
  final modes = <(String, CloudWriteRequirement)>[];
  @override
  Future<CloudPass> admit(
    http.BaseRequest request, {
    CloudWriteRequirement requirement = CloudWriteRequirement.legacy,
  }) {
    modes.add((request.url.path, requirement));
    return super.admit(request, requirement: requirement);
  }
}

class _Units implements AuthBusinessUnitProvider {
  _Units(this.port);
  final WritePort port;
  int started = 0, ended = 0;
  @override
  Future<T> withUnit<T>(
    String uuid,
    Future<T> Function(AuthExecutionContext) body,
  ) async {
    expect(uuid, 'db-1');
    started++;
    try {
      return await AuthExecutionContext.run(port, body);
    } finally {
      ended++;
    }
  }
}

class _RuntimeUploader implements CommunityUploader {
  _RuntimeUploader(this.run, {this.readNextDue});
  final Future<Map<String, int>> Function() run;
  final Future<DateTime?> Function()? readNextDue;
  @override
  Future<UploadRunResult> requestCommunityUpload(String trigger) async {
    await run();
    return const UploadRunResult(runId: 'synthetic', result: 'sent');
  }

  @override
  Future<DateTime?> nextDueAt() async => await readNextDue?.call();
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late NormalSourceFixture f;
  late _Auth auth;
  late _Units units;
  late V3Http api;
  late http.Client client;
  int actual = 0, sequence = 0, budgetCalls = 0;
  final routes = <String>[];
  final uploadBearers = <String?>[];
  var bearer = 'synthetic';
  String? lock;
  var rejectEstimate = false;
  String? expectedCollector;
  late Map<String, Object?> uploadControl;
  FutureOr<void> Function()? recordV3Attempt;
  var captureWorkerWake = false;
  var rejectFirstWindow = false;
  var rejectFirstSchema = false;
  String? schemaRejectedSource;
  final schemaRejectedRequests = <Map<String, Object?>>[];
  final rejectedSources = <String>{};
  final rejected = <Map<String, Object?>>[];
  Completer<void>? holdRaw;
  String? heldAttestationMethod;
  late Completer<void> attestationCalled;
  late Completer<void> releaseAttestation;
  late Completer<void> rawStarted;

  V3Http makeApi({StatusReadCache? statusReads}) => V3Http(
    origin: 'https://example.supabase.co',
    publicKey: 'synthetic',
    client: client,
    token: ({rejected}) async => bearer,
    current: () async => true,
    statusReads: statusReads,
    sendGate: () async {
      budgetCalls++;
      return true;
    },
  );

  setUp(() async {
    f = NormalSourceFixture();
    await f.open();
    auth = _Auth();
    units = _Units(WritePort());
    actual = sequence = budgetCalls = 0;
    routes.clear();
    uploadBearers.clear();
    bearer = 'synthetic';
    lock = null;
    rejectEstimate = false;
    expectedCollector = null;
    uploadControl = ownership.allowedCtl('8');
    recordV3Attempt = null;
    captureWorkerWake = false;
    rejectFirstWindow = false;
    rejectFirstSchema = false;
    schemaRejectedSource = null;
    schemaRejectedRequests.clear();
    rejectedSources.clear();
    rejected.clear();
    holdRaw = null;
    heldAttestationMethod = null;
    attestationCalled = Completer<void>();
    releaseAttestation = Completer<void>();
    rawStarted = Completer<void>();
    await f.store.setMeta('db_incarnation', 'db-1');
    await f.store.db.execute(AuthCommitFence.schema);
    await f.store.db.insert('auth_authority', {
      'id': 1,
      'format_version': 1,
      'db_incarnation': 'db-1',
      'auth_generation': 1,
      'phase': 'stable',
      'owner_id': NormalSourceFixture.owner,
      'login_instance': 'original-login-instance',
    });
    AuthCommitFenceBindings.businessUnits = units;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(AuthSessionWriterLatch.channel, (call) async {
          final id = (call.arguments as Map)['lease_id'] as String;
          if (call.method == 'authLockSessionAcquire') {
            if (lock != null && lock != id) return false;
            lock = id;
            return true;
          }
          if (call.method == 'authLockSessionRelease') {
            expect(lock, id);
            lock = null;
            return null;
          }
          throw MissingPluginException();
        });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(AndroidAttestationProvider.channel, (
          call,
        ) async {
          if (captureWorkerWake && call.method == 'scheduleWork') {
            return {'registered': true};
          }
          expect(AuthExecutionContext.current, isNotNull);
          expect(units.port.open, 0);
          if (call.method == heldAttestationMethod) {
            attestationCalled.complete();
            await releaseAttestation.future;
          }
          if (call.method == 'nextSequence') return ++sequence;
          if (call.method == 'sign') {
            return Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]);
          }
          throw MissingPluginException();
        });
    client = MockClient((request) async {
      actual++;
      expect(
        AuthExecutionContext.current,
        isNotNull,
        reason: 'normal runtime never sends unitless',
      );
      expect(SyncOperationAdmission.ownsCurrentSync, isFalse);
      expect(
        (await f.store.leaseRow('personal_sync'))?['owner'],
        expectedCollector,
      );
      expect(units.port.open, 0, reason: 'HTTP holds no SQL permit');
      final route = request.url.path.split('/functions/v1/').last;
      routes.add(route);
      if (route.startsWith('community-ingest-v3')) await recordV3Attempt?.call();
      if (route == 'community-ingest-v3') {
        uploadBearers.add(request.headers['Authorization']);
      }
      final body =
          (jsonDecode(
                    utf8.decode(
                      request.headers['content-encoding'] == 'gzip'
                          ? gzip.decode(request.bodyBytes)
                          : request.bodyBytes,
                    ),
                  )
                  as Map)
              .cast<String, Object?>();
      final Map<String, Object?> response;
      final event = route == 'community-ingest-v3'
          ? (body['events'] as List).single as Map
          : null;
      final sourceId = event?['source_report_id'] as String?;
      if (sourceId != null && rejectFirstSchema) {
        schemaRejectedSource ??= sourceId;
      }
      if (sourceId != null && sourceId == schemaRejectedSource) {
        schemaRejectedRequests.add(body);
        return http.Response(
          jsonEncode({'error': {'code': 'schema_invalid', 'retryable': false}}),
          422,
        );
      }
      if (rejectFirstWindow &&
          sourceId != null &&
          (rejectedSources.length < 20 || rejectedSources.contains(sourceId))) {
        rejectedSources.add(sourceId);
        rejected.add(body);
        response = {
          'protocol': 3,
          'request_id': body['request_id'],
          'request_digest': v3HashForRequest(body),
          'challenge': null,
          'dataset_revision': '1',
          'eligibility_revision': '1',
          'results': [
            {
              'event_id': event!['event_id'],
              'status': 'rejected',
              'durable': false,
              'attested': false,
              'receipt_id': null,
              'content': null,
              'parse_status': 'not_applicable',
              'publication_status': 'not_applicable',
              'not_public_reason': null,
            },
          ],
        };
      } else if (route == 'community-account/status') {
        response = {'account_upload': uploadControl};
      } else if (route == 'community-ingest-v3/ownership-status') {
        response = ownership.page(account: uploadControl);
      } else {
        response = await f.server.post(
          route,
          body,
          compressed: route == 'community-ingest-v3',
        );
      }
      if (rejectEstimate &&
          route == 'community-ingest-v3' &&
          ((body['events'] as List).single as Map).containsKey(
            'client_observation',
          )) {
        final result = ((response['results'] as List).single as Map)
            .cast<String, Object?>();
        result.addAll({
          'status': 'rejected',
          'durable': false,
          'receipt_id': null,
          'content': null,
          'error': {'code': 'schema_invalid'},
        });
      }
      if (route == 'community-ingest-v3' && holdRaw != null) {
        if (!rawStarted.isCompleted) rawStarted.complete();
        await holdRaw!.future;
      }
      return http.Response(jsonEncode(response), 200);
    });
    api = makeApi();
  });
  tearDown(() async {
    final oldCloud = CloudAvailability.shared;
    CloudAvailability.shared = null;
    oldCloud?.dispose();
    expect(units.port.open, 0);
    expect(lock, isNull);
    AuthCommitFenceBindings.businessUnits = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(AuthSessionWriterLatch.channel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(AndroidAttestationProvider.channel, null);
    client.close();
    await f.close();
  });
  V3AppRuntime runtime({
    bool inject = true,
    SyncSqlParticipation? participation,
    Map<String, Object?> sessionScope = const {},
    SharingStatusService? sharing,
  }) => V3AppRuntime.forTesting(
    auth: auth,
    identity: (owner: NormalSourceFixture.owner, loginEpoch: 'work-log-scope'),
    client: client,
    api: api,
    store: f.store,
    sharing: inject ? (sharing ?? f.sharing) : null,
    participation: participation,
    testUploadSession: () async {
      expect(AuthExecutionContext.current, isNotNull);
      return wire.issued(overrides: sessionScope);
    },
  );
  Future<Map<String, int>> upload(V3AppRuntime value, {UploadSlice? slice}) =>
      value.upload(
        f.context,
        '2.7.5',
        'realtime',
        ownsLease: () async =>
            throw StateError('raw external lease writer forbidden'),
        leaseOwner: 'synthetic-lease',
        slice: slice,
      );
  Future<Map<String, Object?>> legacyAck(
    int index, {
    String status = 'stored',
  }) async {
    final captured = await f.observe(index, 'legacy observation $index');
    final where = [captured.eventId];
    final row = (await f.store.db.query(
      'source_journal',
      where: 'event_id=?',
      whereArgs: where,
    )).single;
    final compact = compactRawEvent(row['raw_event_json'] as String)!;
    await f.store.db.transaction((tx) async {
      await tx.delete('outbox', where: 'event_id=?', whereArgs: where);
      await tx.update(
        'source_journal',
        {
          'raw_event_json': compact,
          'ack_status': status,
          'receipt_id': 'legacy-receipt-$index',
          'acked_at': f.now.toIso8601String(),
          'projection_status': 'projected',
        },
        where: 'event_id=?',
        whereArgs: where,
      );
    });
    return (await f.store.db.query(
      'source_journal',
      where: 'event_id=?',
      whereArgs: where,
    )).single;
  }

  Future<Map<String, int>> recoveryUpload() =>
      runtime(
        sessionScope: {
          'connection_id': f.context['connection_id'],
          'writer_epoch': f.context['writer_epoch'],
        },
      ).upload(
        f.context,
        '2.7.8',
        'recovery',
        ownsLease: () async => throw StateError('unexpected lease route'),
        leaseOwner: 'synthetic-lease',
      );

  Future<void> takeOver() async {
    f.context = {
      ...f.context,
      'connection_id': '77777777-7777-4777-8777-777777777777',
      'writer_epoch': 8,
    };
    await f.bind();
  }

  void useFixtureAccount() {
    final previous = CommunityAuthService.instance;
    CommunityAuthService.instance = auth;
    addTearDown(() => CommunityAuthService.instance = previous);
  }

  test(
    'legacy backfill follows a newer same-binding V3 store of the same original',
    () async {
      useFixtureAccount();
      await f.seed(2);
      final queued = await f.observe(
        1,
        'current',
        trigger: 'raw_backfill:legacy-run',
      );
      // Another report and enqueue alone cannot settle the old item.
      await f.observe(2, 'current');
      final backend = _BackfillReceiptBackend(f);
      await backend.scope();
      expect(await backend.receipt(f.id(1), queued.eventId!), 'pending');
      await f.observe(1, 'current', force: true);
      await upload(runtime());
      expect(await backend.receipt(f.id(1), queued.eventId!), 'stored');
      expect(await backend.receipt(f.id(2), queued.eventId!), 'pending');
      expect(await f.store.meta('raw_receipt:${queued.eventId}'), isNull);
    },
  );

  for (final changeWriter in [false, true]) {
    test('queued backfill follows verified newer content (new writer=$changeWriter)', () async {
      useFixtureAccount();
      await f.seed(1);
      final queued = (await f.observe(
        1, 'original', trigger: 'raw_backfill:legacy-run',
      )).eventId!;
      final backend = _BackfillReceiptBackend(f);
      await backend.scope();
      await SqliteBackfillItems(f.store, backend.check).reset('legacy-run', {
        f.id(1): {'state': 'queued', 'event_id': queued},
      });
      if (changeWriter) {
        await takeOver();
        await backend.scope();
      }
      await f.observe(1, 'new content');
      expect(await backend.receipt(f.id(1), queued), 'pending');
      f.server.receiptState = 'parse_pending';
      final outcome = changeWriter ? await recoveryUpload() : await upload(runtime());
      expect(outcome['acked'], 1);
      expect(await backend.receipt(f.id(1), queued), 'pending');

      final event = f.server.originals.keys.single;
      final receipt = (await f.state.read('receipt:$event'))!;
      await f.state.write('receipt:$event', {...receipt, 'state': 'superseded'});
      expect(await backend.receipt(f.id(1), queued), 'pending');
      await f.state.write('receipt:$event', {...receipt, 'state': 'published'});
      expect(await backend.receipt(f.id(1), queued), 'stored');
    });
  }

  test(
    'legacy backfill refuses a stored receipt from a different binding',
    () async {
      useFixtureAccount();
      await f.seed(1);
      final queued = await f.observe(
        1,
        'current',
        trigger: 'raw_backfill:legacy-run',
      );
      await takeOver();
      await f.observe(1, 'current', force: true);
      final outcome = await recoveryUpload();
      expect(outcome['acked'], 1);
      final backend = _BackfillReceiptBackend(f);
      await backend.scope();
      expect(await backend.receipt(f.id(1), queued.eventId!), 'pending');
    },
  );

  test(
    'legacy backfill refuses an older receipt and a return to older bytes',
    () async {
      useFixtureAccount();
      await f.seed(1);
      await f.observe(1, 'A');
      await upload(runtime());
      final queued = await f.observe(
        1,
        'A',
        trigger: 'raw_backfill:legacy-run',
        force: true,
      );
      await f.observe(1, 'A', force: true);
      final backend = _BackfillReceiptBackend(f);
      await backend.scope();
      expect(await backend.receipt(f.id(1), queued.eventId!), 'pending');

      await f.observe(1, 'B');
      await f.observe(1, 'A');
      await upload(runtime());
      expect(f.server.sent, hasLength(2));
      expect(await backend.receipt(f.id(1), queued.eventId!), 'pending');
    },
  );

  test(
    'current backfill awaits the receipt for the raw bytes still in personal DB',
    () async {
      useFixtureAccount();
      await f.seed(1);
      final queued = await f.observe(
        1,
        'A',
        trigger: 'raw_backfill:current-run',
      );
      await upload(runtime());
      final backend = _BackfillReceiptBackend(f);
      await backend.scope();
      expect(await backend.receipt(f.id(1), queued.eventId!), 'stored');
      await f.personal.rawUpdate(
        'UPDATE report_detail_raw SET raw_sha256=?,raw_zlib=?,raw_size=? WHERE ID=?',
        [
          for (final key in ['raw_sha256', 'raw_zlib', 'raw_size'])
            f.rawRow(f.id(1), 'B')[key],
          f.id(1),
        ],
      );
      expect(await backend.receipt(f.id(1), queued.eventId!), 'pending');
    },
  );

  for (final rejected in [false, true]) {
    test(
      'fine estimate requires the current comparison and rejects false completion (rejected=$rejected)',
      () async {
        useFixtureAccount();
        final id = f.id(1);
        await f.seed(1);
        await f.personal.update(
          'reports',
          {
            '신고명': '장애인구역 불법주차',
            'entry_value': '불법주정차신고-장애인 전용구역 불법주차',
            '범칙금_과태료': '과태료',
            '차량번호': '12가3456',
          },
          where: 'ID=?',
          whereArgs: [id],
        );
        final input = {
          ...legacy.adapter('수용'),
          'penalty_amount': '과태료',
          'entry_value': '',
          'ssnpc_cd': null,
          'ssnpc_type': null,
          'report_name': '',
        };
        await f.observe(1, 'same government response', adapterInput: input);
        await upload(runtime());
        expect(f.server.sent, hasLength(1));

        final sharing = FakeBackfillSharing(
          active: true,
          mayQuery: true,
          origin: originFor(
            grant: f.scope.consentGrantId,
            owner: NormalSourceFixture.owner,
            contributor: f.context['contributor_fingerprint'] as String,
            dataset: f.scope.datasetKey,
            local: f.scope.localDatasetId,
            dbIncarnation: 'db-1',
          ),
        );
        Future<int> resend() => resendFineEstimateIfNeeded(
          store: f.store,
          projectNamespaceOverride: f.scope.projectNamespace,
          sharing: sharing,
        );
        expect(await resend(), 1);
        expect(await f.store.meta('fine_estimate_resend_done'), isNull);
        expect(
          await resend(),
          0,
          reason: 'retry uses the existing resend event',
        );
        expect(await f.store.meta('fine_estimate_resend_done'), isNull);

        final resent = (await f.store.db.query(
          'source_journal',
          where: "capture_trigger='fine_estimate_resend'",
        )).single;
        // An older build could link to a same-raw head without storing its
        // updated comparison. The saved link must be reopened after upgrade.
        await f.state.write('${f.bridge.linkPrefix}${resent['event_id']}', {
          'completion_key': f.bridge.completionKey(id),
        });
        rejectEstimate = rejected;
        f.server.receiptState = 'parse_pending';
        final outcome = await upload(runtime());
        expect(outcome['acked'], rejected ? 0 : 1);
        expect(f.server.sent, hasLength(2));
        final original = (f.server.sent.first['events'] as List).single as Map;
        final event = (f.server.sent.last['events'] as List).single as Map;
        expect(event['raw'], original['raw']);
        expect(event['supplement_sha256'], original['supplement_sha256']);
        expect(
          event['source_revision'],
          greaterThan(original['source_revision'] as int),
        );
        final comparison = event['client_observation'] as Map;
        expect(comparison['fine_estimate'], isA<Map>());
        expect((comparison['amount'] as Map)['confirmed_won'], isNull);
        expect(await resend(), 0);
        expect(await f.store.meta('fine_estimate_resend_done'), isNull);

        if (rejected) return;
        // A receipt poll may finish later. The next scan consumes that proof
        // without generating a third event.
        f.server.receiptState = 'published';
        final eventId = event['event_id'] as String;
        await f.state.write('receipt_due:$eventId', {'ms': 0});
        await upload(runtime());
        expect(f.server.sent, hasLength(2));
        expect(await resend(), 0);
        expect(
          await f.store.meta('fine_estimate_resend_done'),
          contains('|v3:'),
        );
      },
    );
  }

  test(
    'parse_pending wakes at the receipt deadline without another ingest',
    () async {
      final previousAuth = CommunityAuthService.instance;
      CommunityAuthService.instance = _GateAuth(
        f.context['contributor_fingerprint'] as String,
      );
      addTearDown(() => CommunityAuthService.instance = previousAuth);
      await f.store.setMeta(
        'v3_activation:${NormalSourceFixture.owner}/${f.scope.datasetKey}',
        'active',
      );
      f.now = DateTime.fromMillisecondsSinceEpoch(
        f.now.millisecondsSinceEpoch,
        isUtc: true,
      );
      await f.seed(1);
      await f.observe(1, 'retained report ready to send');
      f.server.receiptState = 'parse_pending';
      final uploader = CommunityUploader(
        sharing: f.sharing,
        gate: legacy.FakeGate(),
        tokens: legacy.FakeTokens(),
        appMode: () async => AppMode.standalone,
        supabaseUrl: api.origin,
        publishableKey: 'synthetic',
        clientVersion: '2.7.5',
        openStore: () async => f.store,
      );
      final timers = <_WakeTimer>[];
      final delays = <Duration>[];
      final controller = CommunityUploadController(
        now: () => f.now,
        makeTimer: (delay, wake) {
          delays.add(delay);
          final timer = _WakeTimer(wake);
          timers.add(timer);
          return timer;
        },
      );
      addTearDown(controller.stop);
      controller.start(
        () async => _RuntimeUploader(
          () async => f.send(await f.collect()),
          readNextDue: uploader.nextDueAt,
        ),
        sharing: f.sharing,
      );
      await controller.idle();
      expect(f.server.sent, hasLength(1));
      expect(f.server.receiptCalls, 1);
      final event = (f.server.sent.single['events'] as List).single as Map;
      final id = event['event_id'];
      final due = f.now.add(const Duration(minutes: 15));
      expect(
        await f.state.read('receipt:$id'),
        containsPair('state', 'parse_pending'),
      );
      expect(
        await f.state.read('receipt_due:$id'),
        containsPair('ms', due.millisecondsSinceEpoch),
      );
      Future<NormalUploadBacklog> backlog() => readNormalUploadBacklog(
        db: f.store.db,
        namespace: f.scope.projectNamespace,
        local: f.scope.localDatasetId,
        owner: f.scope.ownerId,
        context: f.context,
      );
      final receipt = (await f.state.read('receipt:$id'))!;
      for (final receiptState in [null, 'received', 'parse_pending']) {
        if (receiptState == null) {
          await f.state.remove('receipt:$id');
        } else {
          await f.state.write('receipt:$id', {...receipt, 'state': receiptState});
        }
        final status = await backlog();
        expect((status.pending, status.serverProcessing, status.completed), (0, 1, 0));
      }
      // 같은 근거를 공유 진행 화면의 값이 그대로 읽는다(채우는 줄을 빼면 0이 된다).
      final jobs = ShareFullSyncJobs(
        db: f.store.db,
        write: f.store.transaction,
        now: () => f.now,
      );
      await jobs.request(f.scope, ShareUploadStartReason.consentGranted);
      final claimed = (await jobs.claim(f.scope))!;
      await f.store.transaction((tx) => jobs.checkedIn(tx, claimed, f.id(1)));
      final shared = await readShareJobProgress(
        db: f.store.db,
        scope: f.scope,
        job: (await jobs.read(f.scope))!,
      );
      expect(
        [shared.pendingReports, shared.completedReports, shared.serverProcessingReports],
        [1, 0, 1],
      );
      await f.state.write('receipt:$id', {...receipt, '_validated': false});
      final unverified = await backlog();
      expect((unverified.pending, unverified.serverProcessing, unverified.completed), (1, 0, 0));
      await f.state.write('receipt:$id', receipt);
      final panel = await uploader.uploadStatus();
      expect((panel.pending, panel.serverProcessing, panel.stored), (0, 1, 0));
      expect(await uploader.nextDueAt(), due);
      expect(controller.scheduledAt, due);
      expect(delays, [const Duration(minutes: 15)]);

      final justBefore = due.subtract(const Duration(milliseconds: 1));
      expect(
        await recoveryDue(f.store, now: justBefore, sharing: f.sharing),
        isFalse,
      );
      expect(await recoveryDue(f.store, now: due, sharing: f.sharing), isTrue);
      f.server.receiptState = 'published';
      f.now = justBefore;
      await f.send(await f.collect());
      expect(f.server.receiptCalls, 1);

      f.now = due;
      timers.single.fire();
      await controller.idle();
      expect(f.server.receiptCalls, 2);
      expect(f.server.sent, hasLength(1));
      expect(
        await f.state.read('receipt:$id'),
        containsPair('state', 'published'),
      );
      expect(await f.state.read('receipt_due:$id'), isNull);
      expect(await uploader.nextDueAt(), isNull);
      expect(controller.scheduledAt, isNull);
    },
  );

  test(
    '197 journal and outbox enter the production v3 path with independent origin and raw checks',
    () async {
      await f.seed(3);
      final earlier = (await f.observe(1, 'earlier saved source')).eventId!;
      final latest = (await f.observe(1, 'latest saved source')).eventId!;
      final mismatched = (await f.observe(2, 'raw must still match')).eventId!;
      final missing = (await f.observe(3, 'raw must still exist')).eventId!;
      await f.personal.update(
        'report_detail_raw',
        f.rawRow(f.id(2), 'different personal bytes'),
        where: 'ID=?',
        whereArgs: [f.id(2)],
      );
      await f.personal.delete(
        'report_detail_raw',
        where: 'ID=?',
        whereArgs: [f.id(3)],
      );

      final original = (await f.store.db.query(
        'source_journal',
        where: 'event_id=?',
        whereArgs: [latest],
      )).single;
      final personal = (await f.source.load(f.id(1))).snapshot!;
      final outbox = await f.store.db.query('outbox');
      expect(
        outbox.map((r) => r['event_id']),
        containsAll([earlier, latest, mismatched, missing]),
      );
      for (final event in [earlier, latest, mismatched, missing]) {
        expect(await f.state.read('${f.bridge.linkPrefix}$event'), isNull);
      }
      expect(
        await f.store.db.rawQuery(
          "SELECT 1 FROM v3_client_state WHERE substr(key,1,12)='observation:' LIMIT 1",
        ),
        isEmpty,
      );
      // Retained compact rows may have content evidence without any
      // original v3 witness. The newer 197 raw rows have legacy-only fields.
      await f.store.db.update(
        'source_journal',
        {
          'raw_event_json': jsonEncode({
            'compact': true,
            'raw': {'sha256': (personal['raw'] as Map)['sha256']},
            'supplement_sha256': personal['supplement_sha256'],
          }),
        },
        where: 'event_id=?',
        whereArgs: [earlier],
      );
      // This marker is created by the upgrade's normal v3 activation. It
      // selects the old outbox for disposition without proving any row's origin.
      await f.store.setMeta(
        'v3_activation:${f.scope.ownerId}/${f.scope.datasetKey}',
        jsonEncode({
          'contributor_fingerprint': f.context['contributor_fingerprint'],
        }),
      );
      expect((await recoveryUpload())['acked'], 1);
      final sent = (f.server.sent.single['events'] as List).single as Map;
      expect(sent['source_report_id'], f.id(1));
      expect(
        (sent['raw'] as Map)['sha256'],
        (personal['raw'] as Map)['sha256'],
      );
      expect(sent['supplement_sha256'], personal['supplement_sha256']);
      expect(await f.state.read('${f.bridge.linkPrefix}$earlier'), isNull);
      final link = (await f.state.read('${f.bridge.linkPrefix}$latest'))!;
      final queue = (await f.store.db.query(
        'v3_source_queue',
        where: 'item_id=?',
        whereArgs: [link['queue_item_id']],
      )).single;
      expect(queue['delivery'], 'delivered');
      final after = (await f.store.db.query(
        'source_journal',
        where: 'event_id=?',
        whereArgs: [latest],
      )).single;
      expect(after['raw_event_json'], original['raw_event_json']);
      expect(
        (await f.state.read('${f.bridge.retryPrefix}$mismatched'))?['reason'],
        'raw_observation_mismatch',
      );
      expect(
        (await f.state.read('${f.bridge.retryPrefix}$missing'))?['reason'],
        isNotNull,
      );
      final dispositions = await f.store.db.query('legacy_outbox_disposition');
      expect(dispositions, isNotEmpty);
      expect(dispositions.every((r) => r['decision'] == 'sealed'), isTrue);
      expect(
        dispositions.map(
          (r) => (jsonDecode(r['value'] as String) as Map)['reason'],
        ),
        contains('origin_evidence_missing'),
      );
    },
  );

  test(
    'legacy compact oldest candidate and full rows recover under a new writer',
    () async {
      await f.seed(21);
      final original = await legacyAck(1);
      // An older saved legacy row need not have a modern personal commit witness.
      await f.personal.delete(
        'sync_meta',
        where: 'key=?',
        whereArgs: [personalCaptureCommitKey(f.id(1))],
      );
      for (var i = 2; i <= 21; i++) {
        await f.observe(i, 'whole observation');
      }
      await takeOver();
      final firstPage = await f.bridge.candidates(
        nowMs: f.now.millisecondsSinceEpoch,
      );
      expect(firstPage, hasLength(20));
      expect(firstPage.last['event_id'], original['event_id']);
      // The production transport reuses a successful account status read.
      // This recovery has one stable status and no simulated time advance.
      api = makeApi(statusReads: StatusReadCache(now: () => f.now));
      // Keep VM error stacks without capturing a test-runner stack chain
      // for every async SQLite callback during the full-page upload.
      final outcome = await Chain.disable(recoveryUpload);
      expect(outcome['acked'], greaterThan(1));
      final event = f.server.sent
          .expand((batch) => batch['events'] as List)
          .cast<Map>()
          .singleWhere((event) => event['source_report_id'] == f.id(1));
      expect(
        event['metadata'],
        containsPair('collection_purpose', 'stored_backfill'),
      );
      expect(event['metadata'], containsPair('freshly_fetched', false));
      final compact = jsonDecode(original['raw_event_json'] as String) as Map;
      expect(
        event['raw'],
        containsPair('sha256', (compact['raw'] as Map)['sha256']),
      );
      expect(event['raw'], containsPair('source', 'crawl'));
      expect(event['raw'], contains('fetched_at'));
      expect(event['supplement_sha256'], compact['supplement_sha256']);
      final link = await f.state.read(
        '${f.bridge.linkPrefix}${original['event_id']}',
      );
      expect(link?['original_binding'], {
        'connection_id': original['connection_id'],
        'consent_grant_id': original['consent_grant_id'],
        'writer_epoch': original['writer_epoch'],
      });
      expect(
        (await f.store.db.query(
          'source_journal',
          where: 'event_id=?',
          whereArgs: [original['event_id']],
        )).single,
        original,
      );
      final backlog = await readNormalUploadBacklog(
        db: f.store.db,
        namespace: f.scope.projectNamespace,
        local: f.scope.localDatasetId,
        owner: f.scope.ownerId,
        context: f.context,
      );
      expect(backlog.completed, outcome['acked']);
      expect(
        routes.where((route) => route == 'community-account/status'),
        hasLength(1),
      );
    },
  );

  test(
    'due holds at both revision extremes leave room for every untried row',
    () async {
      await f.seed(110);
      final held = <Map<String, Object?>>[];
      final ready = <String>[];
      for (var i = 1; i <= 110; i++) {
        if (i >= 6 && i <= 15) {
          await f.observe(i, 'whole observation');
          ready.add(f.id(i));
        } else {
          held.add(await legacyAck(i));
          await f.personal.delete(
            'report_detail_raw',
            where: 'ID=?',
            whereArgs: [f.id(i)],
          );
        }
      }
      await takeOver();
      final initial = f.now;
      expect(await f.bridge.link(now: initial), 0);
      expect(await f.state.entries(f.bridge.retryPrefix), hasLength(100));

      Future<List<Object?>> candidateIds(DateTime at) async {
        final rows = await f.bridge.candidates(nowMs: at.millisecondsSinceEpoch);
        return rows.map((row) => row['source_report_id']).toList();
      }

      expect(
        await candidateIds(initial.add(const Duration(minutes: 2))),
        unorderedEquals(ready),
      );
      f.now = initial.add(const Duration(minutes: 17));
      expect(await candidateIds(f.now), [
        ...ready.reversed,
        for (var i = 110; i > 100; i--) f.id(i),
      ]);
      expect(await f.bridge.link(now: f.now), ready.length);
      final drain = await f.collect();
      await f.send(drain);
      final sent = f.server.sent
          .expand((batch) => batch['events'] as List)
          .map((event) => (event as Map)['source_report_id']);
      expect(sent, unorderedEquals(ready));

      expect(
        await f.bridge.link(now: f.now.add(const Duration(minutes: 1))),
        0,
      );
      final retries = await f.state.entries(f.bridge.retryPrefix);
      expect(retries, hasLength(100));
      for (final original in held) {
        final eventId = original['event_id'];
        expect(
          retries['${f.bridge.retryPrefix}$eventId'],
          containsPair('reason', 'personal_raw_missing'),
        );
      }
      final originals = await f.store.db.query(
        'source_journal',
        where: "ack_status='stored'",
      );
      expect(originals, unorderedEquals(held));
    },
  );

  test(
    'unverified compact rows keep their original obligation while other rows send',
    () async {
      await f.seed(6);
      final originals = <Map<String, Object?>>[];
      for (var index = 1; index <= 5; index++) {
        originals.add(await legacyAck(index));
      }
      final changed = f.rawRow(f.id(2), 'different original');
      await f.personal.update(
        'report_detail_raw',
        changed,
        where: 'ID=?',
        whereArgs: [f.id(2)],
      );
      await f.personal.delete(
        'report_detail_raw',
        where: 'ID=?',
        whereArgs: [f.id(3)],
      );
      await f.personal.update(
        'sync_meta',
        {
          'value': jsonEncode({
            'local_dataset_id': f.scope.localDatasetId,
            'event_id': originals.first['event_id'],
          }),
        },
        where: 'key=?',
        whereArgs: [personalCaptureCommitKey(f.id(4))],
      );
      final invalidJson = '${originals.last['raw_event_json']}<';
      await f.store.db.update(
        'source_journal',
        {'raw_event_json': invalidJson},
        where: 'event_id=?',
        whereArgs: [originals.last['event_id']],
      );
      originals[4] = {...originals.last, 'raw_event_json': invalidJson};
      await f.observe(6, 'normal observation');

      expect((await recoveryUpload())['acked'], 2);
      final sent = f.server.sent
          .expand((batch) => batch['events'] as List)
          .map((event) => (event as Map)['source_report_id'])
          .toSet();
      expect(sent, {f.id(1), f.id(6)});
      const reasons = [
        'raw_observation_mismatch',
        'personal_raw_missing',
        'compact_personal_lineage_unproven',
        'journal_raw_format_unrecognized',
      ];
      for (var i = 0; i < originals.length; i++) {
        final original = originals[i], event = original['event_id'];
        final after = await f.store.db.query(
          'source_journal',
          where: 'event_id=?',
          whereArgs: [event],
        );
        expect(after.single, original);
        final hold = await f.state.read('${f.bridge.retryPrefix}$event');
        final link = await f.state.read('${f.bridge.linkPrefix}$event');
        if (i == 0) {
          expect(hold, isNull);
          expect(link?['queue_item_id'], isA<String>());
        } else {
          expect(hold?['reason'], reasons[i - 1]);
          expect(link, isNull);
        }
      }
      final backlog = await readNormalUploadBacklog(
        db: f.store.db,
        namespace: f.scope.projectNamespace,
        local: f.scope.localDatasetId,
        owner: f.scope.ownerId,
        context: f.context,
      );
      expect(backlog.completed, 2);
      expect(backlog.pending, 1);
      expect(backlog.cannotSend, 3);
    },
  );

  test('held legacy ACK does not authorize an upload under the next writer', () async {
    await f.seed(2);
    final original = await legacyAck(1, status: 'quarantined');
    await f.observe(2, 'normal observation');
    await takeOver();
    expect((await recoveryUpload())['acked'], 1);
    final event = (f.server.sent.single['events'] as List).single as Map;
    expect(event['source_report_id'], f.id(2));
    final eventId = original['event_id'];
    expect(
      (await f.state.read('${f.bridge.retryPrefix}$eventId'))?['reason'],
      'legacy_ack_quarantined',
    );
    expect(
      (await f.store.db.query('source_journal', where: 'event_id=?',
          whereArgs: [eventId])).single,
      original,
    );
  });

  test(
    'linked compact row preserves its identity if personal raw changes before drain',
    () async {
      await f.seed(2);
      final original = await legacyAck(1);
      await f.bridge.link(now: f.now);
      final key = '${f.bridge.linkPrefix}${original['event_id']}';
      final link = (await f.state.read(key))!;
      final originalRaw = (await f.personal.query(
        'report_detail_raw',
        where: 'ID=?',
        whereArgs: [f.id(1)],
      )).single;
      final changed = f.rawRow(f.id(1), 'unrelated current content');
      await f.personal.update(
        'report_detail_raw',
        changed,
        where: 'ID=?',
        whereArgs: [f.id(1)],
      );
      await f.observe(2, 'whole observation');
      expect((await recoveryUpload())['acked'], 1);
      final where = [link['queue_item_id']];
      final pending = (await f.store.db.query(
        'v3_source_queue',
        where: 'item_id=?',
        whereArgs: where,
      )).single;
      expect(pending['delivery'], 'pending');
      expect(
        (await f.state.read(
          '${f.bridge.retryPrefix}${original['event_id']}',
        ))?['reason'],
        'raw_observation_mismatch',
      );
      expect(await f.state.read(key), link);
      await f.personal.update(
        'report_detail_raw',
        originalRaw,
        where: 'ID=?',
        whereArgs: [f.id(1)],
      );
      await f.store.db.update(
        'v3_source_queue',
        {'next_retry_ms': 0},
        where: 'item_id=?',
        whereArgs: where,
      );
      expect((await recoveryUpload())['acked'], 1);
      expect(
        (await f.store.db.query(
          'v3_source_queue',
          where: 'item_id=?',
          whereArgs: where,
        )).single['delivery'],
        'delivered',
      );
      expect(
        await f.state.read('${f.bridge.retryPrefix}${original['event_id']}'),
        isNull,
      );
    },
  );

  test(
    'unwired runtime fails before SQL/session/HTTP and cannot fabricate a unit',
    () async {
      await expectLater(
        upload(runtime(inject: false)),
        throwsA(
          isA<V3Failure>().having(
            (e) => e.code,
            'code',
            'sharing_service_required',
          ),
        ),
      );
      expect(actual, 0);
      expect(units.started, 0);
      expect(sequence, 0);
    },
  );
  List<String> captureStalls() {
    RuntimeDiagnostics.resetUploadStallsForTest();
    final lines = <String>[];
    RuntimeDiagnostics.sink = lines.add;
    addTearDown(() => RuntimeDiagnostics.sink = null);
    return lines;
  }

  void expectStall(List<String> lines, String phase, String code) {
    expect(
      lines.where(
        (line) => line.contains('"event":"uploadStall"') &&
            line.contains('"phase":"$phase"') && line.contains('"code":"$code"'),
      ),
      hasLength(1),
    );
  }

  test(
    'normal V3 drains 125 saved reports without growing gaps between passes',
    () async {
      const total = 125;
      final gateAuth = _GateAuth(
        f.context['contributor_fingerprint'] as String,
      );
      auth = gateAuth;
      final previousAuth = CommunityAuthService.instance;
      CommunityAuthService.instance = gateAuth;
      CommunityUploader.stagingBranchForTest = true;
      var monotonic = Duration.zero;
      final attempts = <Duration>[];
      recordV3Attempt = () => attempts.add(monotonic);
      api = V3Http(
        origin: api.origin,
        publicKey: api.publicKey,
        client: client,
        token: ({rejected}) async => bearer,
        current: () async => true,
        normalSendBudget: SpacedSendBudget(
          minRequestInterval,
          elapsed: () => monotonic,
          sleep: (wait) async => monotonic += wait,
        ),
      );
      addTearDown(() {
        CommunityAuthService.instance = previousAuth;
        CommunityUploader.stagingBranchForTest = null;
        CommunityUploader.v3RuntimeUploadForTest = null;
      });
      SyncSqlParticipation? participation;
      CommunityUploader.v3RuntimeUploadForTest =
          (context, trigger, leaseOwner, runId, runScope) =>
              runtime(participation: participation).upload(
                context,
                '2.7.6',
                trigger,
                ownsLease: () =>
                    f.store.renewLease('upload', leaseOwner, uploadLeaseDuration),
                leaseOwner: leaseOwner,
                fixedRunId: runId,
                fixedRunScope: runScope,
              );
      final uploader = CommunityUploader(
        sharing: f.sharing,
        gate: legacy.FakeGate(),
        tokens: legacy.FakeTokens(),
        appMode: () async => AppMode.standalone,
        supabaseUrl: api.origin,
        publishableKey: 'synthetic',
        clientVersion: '2.7.6',
        openStore: () async => f.store,
      );
      final gaps = <Duration>[];
      _WakeTimer? timer;
      final controller = CommunityUploadController(
        makeTimer: (delay, wake) {
          gaps.add(delay);
          return timer = _WakeTimer(wake);
        },
      );
      addTearDown(controller.stop);
      final logs = captureStalls();
      final attemptsWithParticipation = <bool>[];
      await f.store.releaseLease('upload', 'synthetic-lease');
      controller.start(
        () async => uploader,
        sharing: f.sharing,
        buildParticipating: (permit) async {
          participation = permit;
          attemptsWithParticipation.add(permit?.isLive ?? false);
          return uploader;
        },
      );
      await controller.idle();
      gaps.clear();
      attemptsWithParticipation.clear();
      await f.seed(total);
      for (var index = 1; index <= total; index++) {
        await f.observe(index, 'saved before upload');
      }
      expect((await uploader.uploadStatus()).pending, total);
      Future<void> advanceAfter(int expected) async {
        await controller.idle();
        expect(f.server.sent.length, expected);
        expect(units.started, units.ended);
        expect(await f.store.leaseRow('upload'), isNull);
        final next = timer;
        expect(next, isNotNull);
        timer = null;
        next!.fire();
      }

      await SyncOperationAdmission.runPersonal(
        () async {
          expectedCollector =
              (await f.store.leaseRow('personal_sync'))!['owner'] as String;
          final permit = SyncOperationAdmission.issueSqlParticipation()!;
          // A detached attempt without the collector's permit is the control.
          await expectLater(
            SyncOperationAdmission.runDetached(() => upload(runtime())),
            throwsA(
              isA<V3Failure>().having(
                (error) => error.code, 'code', 'normal_admission_busy',
              ),
            ),
          );
          expectStall(logs, 'v3Admission', 'normal_admission_busy');
          logs.clear();
          RuntimeDiagnostics.resetUploadStallsForTest();
          expect(f.server.sent, isEmpty);
          controller.wakeWithParticipation('realtime', participation: permit);
          await advanceAfter(20);
          await controller.idle();
          expect(f.server.sent.length, 40);
          expect(permit.isLive, isTrue);
        },
        null,
        openStore: () async => f.store,
      );
      expectedCollector = null;
      expect(await f.store.leaseRow('personal_sync'), isNull);
      for (final expected in [40, 60, 80, 100, 120]) {
        await advanceAfter(expected);
      }
      await controller.idle();
      expect(f.server.sent.length, total);
      expect(f.server.originals.length, total);
      expect(attempts.length, greaterThan(total));
      for (var index = 1; index < attempts.length; index++) {
        expect(attempts[index] - attempts[index - 1], minRequestInterval);
      }
      final status = await uploader.uploadStatus();
      expect(status.pending, 0);
      expect(status.stored, total);
      expect(controller.scheduledAt, isNull);
      expect(gaps, List.filled(6, minRequestInterval));
      expect(attemptsWithParticipation, [true, true, ...List.filled(5, false)]);
      expect(logs.where((line) => line.contains('normal_admission_busy')), isEmpty);
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );

  for (final scenario in [
    'upload preflight',
    'controller admission',
    'controller admission after progress',
    'rejected ACK window',
    'definitive 422 across upload windows',
    'V3 admission',
    'sharing revoked',
    'official account mismatch',
    'writer superseded',
    'ownership hold',
    'consent absent',
    'V3 body failure',
  ]) {
    final duringPreflight = scenario == 'upload preflight';
    final afterProgress = scenario == 'controller admission after progress';
    final rejectedWindow = scenario == 'rejected ACK window';
    final schemaRejected = scenario == 'definitive 422 across upload windows';
    final transient =
        duringPreflight ||
        scenario == 'controller admission' ||
        afterProgress ||
        scenario == 'V3 admission';
    test(
      transient
          ? 'saved V3 queue resumes after transient gate failure at $scenario'
          : 'saved V3 queue handles $scenario',
      () async {
        const official = 'synthetic-official';
        f.context['dataset_key'] = datasetKeyForOfficialId(official);
        f.context['policy_version'] = '2026-09-28.1';
        f.context['consent_text_sha256'] = fakePolicyHash;
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(AppPrefsKeys.appMode, 'standalone');
        await prefs.setString(AppPrefsKeys.standaloneUsername, official);
        f.state = SqlV3State(
          f.store.db,
          v3StateScope(
            owner: NormalSourceFixture.owner,
            local: NormalSourceFixture.local,
            dataset: f.context['dataset_key'],
          ),
        );
        await f.state.initialize();
        await f.bind();
        FlutterSecureStorage.setMockInitialValues({
          CommunityGate.connectionStorageKey: jsonEncode(f.context),
        });
        final gateAuth = _GateAuth(
          f.context['contributor_fingerprint'] as String,
        )..setPhase(CommunityAccountPhase.connected);
        auth = gateAuth;
        final originalAuth = CommunityAuthService.instance;
        CommunityAuthService.instance = gateAuth;
        CommunityUploader.stagingBranchForTest = true;
        addTearDown(() {
          CommunityAuthService.instance = originalAuth;
          CommunityUploader.stagingBranchForTest = null;
          CommunityUploader.v3RuntimeUploadForTest = null;
        });
        final status = statusJson(fingerprint: gateAuth.fingerprint);
        status['consent'] = {
          ...(status['consent'] as Map),
          'grant_id': f.context['consent_grant_id'],
        };
        status['ingest'] = {
          'contracts': [2, 3],
          'raw_policy_version': '2026-09-28.1',
        };
        status['account_upload'] = ownership.allowedCtl('8');
        status['connection'] = {
          'status': 'active',
          'bound_to_current_session': true,
          'writer_epoch': f.context['writer_epoch'],
        };
        status['official_account'] = {'dataset_key': f.context['dataset_key']};
        final account = FakeAccountServer(status: () => status);
        final config = testAuthConfig();
        var cacheNow = DateTime.utc(2026, 11, 23);
        final gate = CommunityGate(
          checkDataOwner: ownerOk,
          config: config,
          auth: gateAuth,
          store: f.store,
          projectNamespace: () => legacy.kNs,
          accountClient: CommunityAccountClient(
            supabaseUrl: config.supabaseUrl,
            publishableKey: config.publishableKey,
            client: account.client,
            statusReads: StatusReadCache(now: () => cacheNow),
          ),
          configStatus: () => 'ok',
          appMode: () => 'standalone',
          officialAccountId: () async => official,
        );
        addTearDown(gate.dispose);
        f.sharing = assembleSharingStatus(
          store: f.store,
          // Drive this sequence's expiry through expireGate() below. Native
          // tests separately cover a check that becomes stale inside a unit.
          requireFreshSharing: afterProgress
              ? () async => gate.sharingVerdict(
                  await gate.requireFresh(maxAge: const Duration(hours: 1)),
                )
              : gate.requireFreshSharing,
        );
        expect((await gate.refreshNow()).canEnter, isTrue);
        final total = afterProgress
            ? 45
            : (rejectedWindow || schemaRejected ? 21 : 1);
        await f.seed(total);
        for (var index = 1; index <= total; index++) {
          expect(
            (await f.observe(index, 'pending across gate recovery')).eventId,
            isNotNull,
          );
        }
        rejectFirstWindow = rejectedWindow;
        rejectFirstSchema = schemaRejected;
        await f.store.releaseLease('upload', 'synthetic-lease');

        void expireGate() {
          cacheNow = cacheNow.add(const Duration(seconds: 31));
          gate.invalidate('test_transient_gate');
        }

        CommunityUploader.v3RuntimeUploadForTest =
            (context, trigger, leaseOwner, runId, runScope) async {
              if (scenario == 'V3 body failure') {
                throw const AuthFenceWait('ownership_control_changed');
              }
              if (scenario == 'V3 admission' && account.statusCalls == 1) {
                account.statusFailures = 1;
                expireGate();
              }
              return runtime(
                sessionScope: {'dataset_key': f.context['dataset_key']},
              ).upload(
                context,
                '2.7.6',
                trigger,
                ownsLease: () => f.store.renewLease(
                  'upload',
                  leaseOwner,
                  uploadLeaseDuration,
                ),
                leaseOwner: leaseOwner,
                fixedRunId: runId,
                fixedRunScope: runScope,
              );
            };
        var preflightCalls = 0;
        final liveGate = LiveGateCheck(gate);
        final uploader = CommunityUploader(
          sharing: f.sharing,
          gate: liveGate,
          tokens: legacy.FakeTokens(),
          appMode: () async {
            if (preflightCalls++ == 0 && duringPreflight) {
              account.statusFailures = 1;
              expireGate();
            }
            return AppMode.standalone;
          },
          supabaseUrl: api.origin,
          publishableKey: 'synthetic',
          clientVersion: '2.7.6',
          openStore: () async => f.store,
        );
        final gaps = <Duration>[];
        _WakeTimer? timer;
        final controller = CommunityUploadController(
          makeTimer: (delay, wake) {
            gaps.add(delay);
            return timer = _WakeTimer(wake);
          },
        );
        addTearDown(controller.stop);
        switch (scenario) {
          case 'controller admission':
            account.statusFailures = 1;
            expireGate();
          case 'sharing revoked':
          case 'consent absent':
            status['consent'] = {
              'state': scenario == 'sharing revoked' ? 'revoked' : 'none',
            };
            expireGate();
          case 'official account mismatch':
            status['official_account'] = {
              'dataset_key': datasetKeyForOfficialId(
                'another-synthetic-official',
              ),
            };
            expireGate();
          case 'writer superseded':
            status['connection'] = {'status': 'superseded'};
            expireGate();
          case 'ownership hold':
            uploadControl = {...ownership_support.blocked(), 'revision': '9'};
            status['account_upload'] = uploadControl;
            expireGate();
        }
        final logs = captureStalls();
        controller.start(
          () async => uploader,
          sharing: f.sharing,
          writerDecision: () => liveGate.writerDecision,
          nextSharingJobDue:
              transient ||
                  rejectedWindow ||
                  schemaRejected ||
                  scenario == 'V3 body failure'
              ? null
              : () async => DateTime.now().toUtc(),
        );
        await controller.idle();
        if (schemaRejected) {
          expect(schemaRejectedRequests, hasLength(1));
          expect(f.server.sent, hasLength(19));
          final original = schemaRejectedRequests.single;
          final event = (original['events'] as List).single as Map;
          final id = event['event_id'] as String;
          expect(await f.state.read('batch:$id'), original);
          expect(await f.state.read('qbatch:$id'), original);
          expect(
            (await f.state.read('quarantined:$id'))?['reason'],
            'definitive_reject_schema_invalid',
          );
          expect(await f.state.read('tracking:$id'), isNull);
          expect(await f.state.read('receipt_due:$id'), isNull);
          expect(gaps, [minRequestInterval]);
          timer!.fire();
          await controller.idle();
          expect(f.server.originals, hasLength(total - 1));
          expect(schemaRejectedRequests, hasLength(1));
          expect(await uploader.nextDueAt(), isNull);
          expect(controller.scheduledAt, isNull);
          controller.stop();
          controller.start(() async => uploader, sharing: f.sharing);
          await controller.idle();
          expect(schemaRejectedRequests, hasLength(1));
          expect(f.server.sent, hasLength(total - 1));
          return;
        }
        if (rejectedWindow) {
          expect(f.server.sent, isEmpty);
          expect(rejected, hasLength(20));
          expect(rejectedSources, hasLength(20));
          expect(gaps, [const Duration(seconds: 30)]);
          final rejectedIds = rejected.map((body) {
            final event = (body['events'] as List).single as Map;
            return event['event_id'] as String;
          });
          for (final id in rejectedIds) {
            final tracking = (await f.state.read('tracking:$id'))!;
            expect(
              ((tracking['ack'] as Map)['results'] as List).single,
              containsPair('status', 'rejected'),
            );
            expect(await f.state.read('batch:$id'), isNull);
            expect(await f.state.read('receipt_due:$id'), isNull);
          }
          timer!.fire();
          await controller.idle();
          expect(f.server.originals, hasLength(1));
          expect(rejected, hasLength(20));
          expect(await uploader.nextDueAt(), isNull);
          expect((await uploader.uploadStatus()).stored, 1);
          expect(controller.scheduledAt, isNull);
          controller.stop();
          controller.start(() async => uploader, sharing: f.sharing);
          await controller.idle();
          expect(rejected, hasLength(20));
          expect(f.server.originals, hasLength(1));
          expect(controller.scheduledAt, isNull);
          return;
        }
        if (afterProgress) {
          expect(f.server.sent, hasLength(20));
          timer!.fire();
          await controller.idle();
          expect(f.server.sent, hasLength(40));
          account.statusFailures = 1;
          expireGate();
          timer!.fire();
          await controller.idle();
          expect(f.server.sent, hasLength(40));
          expect(gate.state.state, 'cloud_unavailable');
          expect(gaps, [
            minRequestInterval,
            minRequestInterval,
            const Duration(seconds: 30),
          ]);
          timer!.fire();
          await controller.idle();
          expect(f.server.originals, hasLength(total));
          expect((await uploader.uploadStatus()).pending, 0);
          expect(controller.scheduledAt, isNull);
          expectStall(logs, 'nextDue', 'gate_retry_scheduled');
          return;
        }
        expect(f.server.sent.length, 0);
        if (!transient) {
          final runs = await f.store.db.query(
            'upload_runs',
            columns: ['result', 'error_code'],
          );
          switch (scenario) {
            case 'sharing revoked':
              // This fixture has verified G1 history. Revocation resets
              // the previous session and sends the gate back to login.
              expect(
                (await gate.refreshNow(silent: true)).state,
                'kakao_required',
              );
            case 'consent absent':
              expect(gate.state.state, 'consent_required');
            case 'official account mismatch':
              expect(gate.state.state, 'official_account_mismatch');
            case 'writer superseded':
              expect(gate.writerSuperseded, isTrue);
            case 'ownership hold':
              expect(
                (runs.single['result'], runs.single['error_code']),
                ('blocked_gate', 'ownership_blocked'),
              );
              final hold = await uploader.requestCommunityUpload('recovery');
              expect(
                (hold.result, hold.errorCode),
                ('ownership_blocked', 'ownership_blocked'),
              );
              expect(f.server.sent.length, 0);
            case 'V3 body failure':
              expect(runs.single['result'], 'failed');
              expect(runs.single['error_code'], 'AuthFenceWait');
              expectStall(logs, 'v3Execution', 'ownership_control_changed');
              expect(controller.scheduledAt, isNotNull);
              return;
          }
          expect(controller.scheduledAt, isNull);
          return;
        }
        expect(preflightCalls, scenario == 'controller admission' ? 0 : 1);
        if (scenario != 'controller admission') {
          final attempts = await f.store.db.query(
            'upload_runs',
            columns: ['error_code'],
          );
          expect(
            attempts.single['error_code'],
            duringPreflight ? 'cloud_unavailable' : 'sharing_status_unknown',
          );
        } else {
          expect(gate.state.state, 'cloud_unavailable');
        }
        expect(gaps, [const Duration(seconds: 30)]);
        timer!.fire();
        await controller.idle();
        expect(gate.canEnter, isTrue);
        expect(f.server.sent.length, 1);
        expect((await uploader.uploadStatus()).pending, 0);
        expect(controller.scheduledAt, isNull);
        expectStall(logs, 'nextDue', 'gate_retry_scheduled');
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );
  }

  test(
    'Android V3 releases the sharing unit before refreshing an expired gate',
    () async {
      const official = 'synthetic-official';
      const dbUuid = AuthProductHostFixture.dbUuid;
      OwnershipBroker.resetEngineForTest();
      addTearDown(OwnershipBroker.resetEngineForTest);
      final host = await AuthProductHostFixture.createUnboundAndroidChannel();
      addTearDown(host.dispose);
      final boot = await AuthControlBootstrap(
        client: host.client,
        firstBind: FixtureFirstBind(),
        bootstrapDb: () async => dbUuid,
        newId: controlV2NewNonce,
      ).run(endCapabilityOnFailure: true);
      expect(boot.status, ControlBootstrapStatus.ran);
      await f.store.setMeta('db_incarnation', dbUuid);
      await f.store.db.update('auth_authority', {'db_incarnation': dbUuid});
      f.context['dataset_key'] = datasetKeyForOfficialId(official);
      f.context['policy_version'] = '2026-09-28.1';
      f.state = SqlV3State(
        f.store.db,
        v3StateScope(
          owner: NormalSourceFixture.owner,
          local: NormalSourceFixture.local,
          dataset: f.context['dataset_key'],
        ),
      );
      await f.state.initialize();
      await f.bind();
      FlutterSecureStorage.setMockInitialValues({
        CommunityGate.connectionStorageKey: jsonEncode(f.context),
      });
      final gateAuth = _GateAuth(f.context['contributor_fingerprint'] as String)
        ..setPhase(CommunityAccountPhase.connected);
      final status = statusJson(fingerprint: gateAuth.fingerprint);
      status['consent'] = {
        ...(status['consent'] as Map),
        'grant_id': f.context['consent_grant_id'],
      };
      status['ingest'] = {
        'contracts': [2, 3],
        'raw_policy_version': '2026-09-28.1',
      };
      status['connection'] = {
        'status': 'active',
        'bound_to_current_session': true,
        'connection_id': f.context['connection_id'],
        'writer_epoch': f.context['writer_epoch'],
      };
      status['account_upload'] = ownership.allowedCtl('8');
      final account = FakeAccountServer(status: () => status);
      final config = testAuthConfig();
      var cacheNow = DateTime.utc(2026, 11, 22);
      final cache = StatusReadCache(now: () => cacheNow);
      CloudAvailability.shared = CloudAvailability(f.store, config.supabaseUrl);
      final probe = V3Http(
        origin: config.supabaseUrl,
        publicKey: config.publishableKey,
        statusReads: cache,
        client: client,
        token: ({rejected}) async => gateAuth.tokenResult,
        current: () async => true,
      );
      final gate = CommunityGate(
        checkDataOwner: ownerOk,
        config: config,
        auth: gateAuth,
        store: f.store,
        accountClient: CommunityAccountClient(
          supabaseUrl: config.supabaseUrl,
          publishableKey: config.publishableKey,
          client: account.client,
          statusReads: cache,
        ),
        configStatus: () => 'ok',
        appMode: () => 'standalone',
        officialAccountId: () async => official,
      );
      addTearDown(gate.dispose);
      var expired = false;
      f.sharing = assembleSharingStatus(
        store: f.store,
        requireFreshSharing: () => expired
            ? gate.requireFresh(maxAge: Duration.zero)
            : gate.requireFresh(maxAge: const Duration(hours: 1)),
      );
      AuthControlSharing.bind(
        service: f.sharing,
        mayQueryServer: f.sharing.mayQueryServer,
        isSharingActive: f.sharing.isSharingActive,
      );
      addTearDown(AuthControlSharing.unbind);
      AuthCommitFenceBindings.businessUnits = M1fAuthBusinessUnits(
        client: host.client,
        newId: controlV2NewNonce,
      );
      expect((await gate.refreshNow()).canEnter, true);
      final initialStatus = account.statusCalls;

      for (final duringStatusLoad in [true, false]) {
        cacheNow = cacheNow.add(const Duration(seconds: 31));
        final logs = captureStalls();
        final before = account.statusCalls;
        final rawBefore = actual;
        Future<void> check({SyncSqlParticipation? participation}) => NormalV3Writer.run<void>(
          store: f.store,
          sharing: f.sharing,
          owner: NormalSourceFixture.owner,
          readSession: auth.externalAuthSession,
          participation: participation,
          body: (writer) => CloudAvailability.withWriteExecutor(
            writer.atomic,
            () async {
              await writer.atomic((tx) async {
                await f.store.setMeta('resume_probe', 'written', tx);
              });
              expired = true;
              if (duringStatusLoad) {
                await probe.post(
                  'community-account/status',
                  {'connection_id': f.context['connection_id']},
                  cloudWriteRequirement: CloudWriteRequirement.normalV3,
                );
              } else {
                await PublicationFence.forDb(dbUuid).exclusive(
                  () => writer.verifyRead((_) async {}),
                );
              }
            },
          ),
        );
        Future<void> expectYield(Future<void> run) => expectLater(
          run.timeout(const Duration(seconds: 15)),
          throwsA(isA<AuthFreshSharingRequired>()),
        );
        if (duringStatusLoad) {
          await SyncOperationAdmission.runPersonal(
            () async {
              final participation = SyncOperationAdmission.issueSqlParticipation()!;
              await expectYield(check(participation: participation));
              expect(participation.isLive, true);
            },
            null,
            openStore: () async => f.store,
          );
        } else {
          await expectYield(check());
        }
        expect(
          expired,
          isTrue,
          reason: 'the writer must reach the explicit expiration in the fixture',
        );
        expect(account.statusCalls, before);
        expect(actual, rawBefore);
        expect(logs.any((line) =>
            line.contains('"event":"unit"') && line.contains('"stage":"ended"')), true);
        expired = false;
        expect((await gate.refreshNow()).canEnter, true);
      }
      expect(account.statusCalls, initialStatus + 2);
      await f.seed(1);
      await f.observe(1, 'saved across the fresh gate boundary');
      final result = await upload(runtime(sessionScope: {
        'dataset_key': f.context['dataset_key'],
      }));
      expect(result['acked'], 1);
      expect(f.server.sent, hasLength(1));
    },
    skip: Platform.environment['SR_CONTROL_RECOVERY_HOST'] == null
        ? 'requires actual Android channel host'
        : false,
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'Android upload resumes after collection when the status cache expires',
    () async {
      const officialAccount = 'synthetic-official';
      const dbUuid = AuthProductHostFixture.dbUuid;
      OwnershipBroker.resetEngineForTest();
      addTearDown(OwnershipBroker.resetEngineForTest);
      final host = await AuthProductHostFixture.createUnboundAndroidChannel();
      addTearDown(host.dispose);
      final boot = await AuthControlBootstrap(
        client: host.client,
        firstBind: FixtureFirstBind(),
        bootstrapDb: () async => dbUuid,
        newId: controlV2NewNonce,
      ).run(endCapabilityOnFailure: true);
      expect(boot.status, ControlBootstrapStatus.ran);
      await f.store.setMeta('db_incarnation', dbUuid);
      await f.store.db.update('auth_authority', {'db_incarnation': dbUuid});
      f.context['dataset_key'] = datasetKeyForOfficialId(officialAccount);
      f.context['policy_version'] = '2026-09-28.1';
      f.state = SqlV3State(
        f.store.db,
        v3StateScope(
          owner: NormalSourceFixture.owner,
          local: NormalSourceFixture.local,
          dataset: f.context['dataset_key'],
        ),
      );
      await f.state.initialize();
      await f.bind();
      FlutterSecureStorage.setMockInitialValues({
        CommunityGate.connectionStorageKey: jsonEncode(f.context),
      });
      final gateAuth = _GateAuth(f.context['contributor_fingerprint'] as String)
        ..setPhase(CommunityAccountPhase.connected);
      final status = statusJson(fingerprint: gateAuth.fingerprint);
      status['consent'] = {
        ...(status['consent'] as Map),
        'grant_id': f.context['consent_grant_id'],
      };
      status['ingest'] = {
        'contracts': [2, 3],
        'raw_policy_version': '2026-09-28.1',
      };
      status['connection'] = {
        'status': 'active',
        'bound_to_current_session': true,
        'connection_id': f.context['connection_id'],
        'writer_epoch': f.context['writer_epoch'],
      };
      final account = FakeAccountServer(status: () => status);
      final gate = CommunityGate(
        checkDataOwner: ownerOk,
        config: testAuthConfig(),
        auth: gateAuth,
        store: f.store,
        accountClient: account.accountClient(),
        configStatus: () => 'ok',
        appMode: () => 'standalone',
        officialAccountId: () async => officialAccount,
      );
      addTearDown(gate.dispose);
      CloudAvailability.shared = CloudAvailability(f.store, testAuthConfig().supabaseUrl);
      var expireDuringUpload = false;
      f.sharing = assembleSharingStatus(
        store: f.store,
        requireFreshSharing: () async {
          if (expireDuringUpload &&
              CloudAvailability.operationWriteExecutor != null) {
            expireDuringUpload = false;
            gate.invalidate('fixture_status_expired');
          }
          return gate.requireFresh(maxAge: const Duration(hours: 1));
        },
      );
      AuthControlSharing.bind(
        service: f.sharing,
        mayQueryServer: f.sharing.mayQueryServer,
        isSharingActive: f.sharing.isSharingActive,
      );
      addTearDown(AuthControlSharing.unbind);
      AuthCommitFenceBindings.businessUnits = M1fAuthBusinessUnits(
        client: host.client,
        newId: controlV2NewNonce,
      );
      final firstStatus = await gate.refreshNow();
      expect(firstStatus.canEnter, isTrue, reason: firstStatus.state);
      final sessionScope = {'dataset_key': f.context['dataset_key']};
      await f.seed(3);
      final first = await SyncOperationAdmission.runPersonal(
        () async {
          expectedCollector =
              (await f.store.leaseRow('personal_sync'))!['owner'] as String;
          await f.observe(1, 'collector observation');
          final result = await upload(runtime(
            participation: SyncOperationAdmission.issueSqlParticipation(),
            sessionScope: sessionScope,
          ));
          await f.observe(2, 'remaining observation');
          return result;
        },
        null,
        openStore: () async => f.store,
      );
      expect(first?['acked'], 1, reason: 'counts=$first routes=$routes');
      expectedCollector = null;
      expect(await f.store.leaseRow('personal_sync'), isNull);

      expect(await DbOptimize.needsRun(), isTrue);
      await f.store.setMeta(
        'raw_backfill',
        '{"state":"paused","reason":"sync_busy"}',
      );

      final failures = <Object>[];
      final acknowledgements = <int>[];
      final controller = CommunityUploadController(
        onFailure: (error, _) => failures.add(error),
      );
      addTearDown(controller.stop);
      final before = account.statusCalls;
      expireDuringUpload = true;
      await expectLater(
        upload(runtime(sessionScope: sessionScope)),
        throwsA(isA<AuthFreshSharingRequired>()),
      );
      expect(expireDuringUpload, isFalse);
      expect(account.statusCalls, before);
      expect(f.server.sent, hasLength(1));
      final refreshed = await Future.wait([
        gate.requireFresh(maxAge: const Duration(hours: 1)),
        gate.requireFresh(maxAge: const Duration(hours: 1)),
      ]);
      expect(refreshed.every((status) => status.canEnter), true);
      bearer = 'synthetic-refreshed';
      controller.start(
        () async => _RuntimeUploader(() async {
          final result = await upload(runtime(sessionScope: sessionScope));
          acknowledgements.add(result['acked']!);
          return result;
        }),
        sharing: f.sharing,
      );
      await controller.idle();
      expect(failures, isEmpty);
      expect(acknowledgements, [1]);
      expect(account.statusCalls, before + 1);
      expect(f.server.sent, hasLength(2));

      await f.observe(3, 'remaining observation with optimization marker');
      await f.store.setMeta('raw_backfill', '{"state":"waiting_optimize"}');
      controller.wake('recovery');
      await controller.idle();
      expect(failures, isEmpty);
      expect(acknowledgements, [1, 1]);
      expect(f.server.sent, hasLength(3));
      expect(uploadBearers, [
        'Bearer synthetic',
        'Bearer synthetic-refreshed',
        'Bearer synthetic-refreshed',
      ]);
      expect(await f.store.leaseRow('personal_sync'), isNull);
    },
    skip: Platform.environment['SR_CONTROL_RECOVERY_HOST'] == null
        ? 'requires actual Android channel host'
        : false,
    timeout: const Timeout(Duration(minutes: 3)),
  );

  for (final (method, phase, fails) in [
    ('nextSequence', UploadStep.attestationSequence, false),
    ('sign', UploadStep.attestationSign, true),
    ('http', UploadStep.request, false),
    ('sharing', UploadStep.sharingCheck, false),
  ]) {
    test('SR_U2 pairs the held ${phase.name} upload step', () async {
      await f.seed(2);
      await f.observe(1, 'synthetic report one');
      await f.observe(2, 'synthetic report two');
      final lines = captureStalls();
      final heldResponse = switch (method) {
        'http' => rawStarted,
        _ => attestationCalled,
      };
      switch (method) {
        case 'http':
          holdRaw = releaseAttestation;
        case 'sharing':
          f.sharing = SharingStatusService(serverCheck: () async {
            if (!heldResponse.isCompleted) heldResponse.complete();
            await releaseAttestation.future;
            return SharingServerDecision.allowed;
          });
        default:
          heldAttestationMethod = method;
      }
      final work = upload(runtime());
      final result = fails
          ? expectLater(work, throwsA(isA<PlatformException>()))
          : work.then((value) => expect(value['acked'], 2));
      Iterable<Map<String, Object?>> steps() => lines
          .map((line) => (jsonDecode(line.substring(6)) as Map)
              .cast<String, Object?>())
          .where((row) => row['event'] == 'uploadStep');
      try {
        await heldResponse.future;
        final pending = <int, String>{};
        for (final row in steps()) {
          final call = row['call'] as int;
          if (row['stage'] == 'start') {
            pending[call] = row['phase'] as String;
          } else {
            pending.remove(call);
          }
        }
        expect(pending.values.last, phase.name);
      } finally {
        heldAttestationMethod = null;
        if (fails) {
          releaseAttestation.completeError(
            PlatformException(code: 'synthetic_private_value'),
          );
        } else {
          releaseAttestation.complete();
        }
        await result;
      }
      final pair = steps().where((row) => row['phase'] == phase.name).toList();
      expect(pair.map((row) => row['stage']), ['start', fails ? 'error' : 'result']);
      expect(pair.first['call'], pair.last['call']);
      final allowedPhases = UploadStep.values.map((value) => value.name).toSet();
      for (final row in steps()) {
        expect(allowedPhases, contains(row['phase']));
        expect(row.keys, everyElement(isIn([
          'v', 'pid', 'source', 'seq', 'event', 'stage', 'phase', 'call',
          'caller', 'trigger', 'run',
        ])));
      }
      expect(steps().map(jsonEncode).join(), isNot(contains('synthetic_private_value')));
    });
  }

  test(
    'a fresh slice acknowledges deferred settlements before its first ingest',
    () async {
      final previousAuth = CommunityAuthService.instance;
      CommunityAuthService.instance = auth;
      addTearDown(() => CommunityAuthService.instance = previousAuth);
      await f.seed(2);
      await f.observe(1, 'settles in the first slice');
      await f.store.setMeta(
        ownershipUploadKey('db-1', f.scope.ownerId),
        jsonEncode(uploadControl),
      );
      var expireAfterSettlement = false;
      recordV3Attempt = () {
        if (routes.last == 'community-ingest-v3') {
          expireAfterSettlement = true;
        }
      };
      final sharing = SharingStatusService(
        serverCheck: () async => SharingServerDecision.allowed,
        uploadFreshness: (_, _) async {
          if (expireAfterSettlement &&
              (await f.state.entries('settlement:')).isNotEmpty) {
            return SharingServerDecision.unknown;
          }
          return SharingServerDecision.allowed;
        },
      );
      final slice = UploadSlice();
      final app = runtime(sharing: sharing);
      final first = await upload(app, slice: slice);
      expect(first['yielded_for_fresh_status'], 1);
      expect(f.server.sent, hasLength(1));

      final settled = (await f.state.entries('settlement:')).values.single;
      Future<Object?> delivery() async => (await f.store.db.query(
        'v3_source_queue',
        columns: ['delivery'],
        where: 'scope=? AND item_id=?',
        whereArgs: [settled['scope'], settled['item_id']],
      )).single['delivery'];
      expect(settled['kind'], 'delivered');
      expect(await delivery(), 'pending');

      await f.observe(2, 'first new ingest after refresh');
      expireAfterSettlement = false;
      final beforeIngest = <Object?>[];
      recordV3Attempt = () async {
        if (routes.last == 'community-ingest-v3') {
          beforeIngest.add(await delivery());
        }
      };
      await upload(app, slice: slice);
      expect(f.server.sent, hasLength(2));
      expect(
        beforeIngest,
        ['delivered'],
        reason:
            'the previous slice must be acknowledged before the next ingest',
      );
    },
  );

  test('normal runtime drains ACKs and receipts across three status lifetimes', () async {
    const total = 50;
    final oldAuth = CommunityAuthService.instance;
    auth = _GateAuth(f.context['contributor_fingerprint'] as String);
    CommunityAuthService.instance = auth;
    CommunityUploader.stagingBranchForTest = true;
    addTearDown(() {
      CommunityAuthService.instance = oldAuth;
      CommunityUploader.stagingBranchForTest = null;
    });
    await f.seed(total);
    for (var id = 1; id <= total; id++) {
      await f.observe(id, 'saved over multiple freshness windows');
    }
    await f.store.releaseLease('upload', 'synthetic-lease');
    await f.store.setMeta(
      ownershipUploadKey('db-1', f.scope.ownerId), jsonEncode(uploadControl),
    );
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(AppPrefsKeys.appMode, AppMode.standalone.name);
    await prefs.setBool(AppPrefsKeys.secureStorageV10Migrated, true);
    const initialStamp = 'confirmed:11111111-1111-4111-8111-111111111111';
    await f.store.setMeta(statusVerificationKey, initialStamp);
    captureWorkerWake = true;
    f.server.receiptState = 'published';
    final logs = captureStalls();
    var elapsed = Duration.zero;
    var verifiedAt = Duration.zero;
    var opened = 0;
    var intentCount = 0;
    var firstSendPreparations = 0;
    var refreshes = 0;
    var nextPanel = const Duration(seconds: 10);
    var nextWorker = const Duration(seconds: 30);
    var panelReads = 0, workers = 0, workerStatusReads = 0;
    recordV3Attempt = () async {
      elapsed += switch (routes.last) {
        'community-ingest-v3' => const Duration(seconds: 9),
        'community-ingest-v3/receipts' => const Duration(seconds: 3),
        _ => Duration.zero,
      };
      if (elapsed >= nextPanel) {
        nextPanel += const Duration(seconds: 10);
        await readNormalUploadBacklog(
          db: f.store.db, namespace: f.scope.projectNamespace,
          local: f.scope.localDatasetId, context: f.context, owner: f.scope.ownerId,
        );
        panelReads++;
      }
      if (elapsed >= nextWorker) {
        nextWorker += const Duration(seconds: 30);
        workers++;
        await AuthExecutionContext.runOutsideUnit(() => runCommunityUploadTask(
          communityRecoveryTaskName, openStore: () async => f.store,
          verifyGate: (store, _) async {
            workerStatusReads++;
            await store.setMeta(statusVerificationKey,
              'pending:11111111-1111-4111-8111-111111111111');
            return HeadlessGate.transient;
          },
          upload: (_) async => fail('worker must leave the active lease alone'),
        ));
      }
    };
    final sharing = SharingStatusService(
      serverCheck: () async {
        if (elapsed - verifiedAt > communityGateFreshMaxAge ||
            await hasPendingStatusVerification(f.store.db)) {
          throw const AuthFreshSharingRequired();
        }
        return SharingServerDecision.allowed;
      },
      uploadFreshness: (maxAge, refresh) async {
        final linked = (await f.state.entries('intent_item:')).length;
        elapsed += Duration(seconds: linked - intentCount);
        intentCount = linked;
        if (f.server.sent.isEmpty) firstSendPreparations = intentCount;
        if (elapsed - verifiedAt <= maxAge) return SharingServerDecision.allowed;
        if (!refresh) return SharingServerDecision.unknown;
        expect(await f.store.leaseRow('upload'), isNull);
        expect(AuthExecutionContext.current, isNull);
        refreshes++;
        verifiedAt = elapsed;
        return SharingServerDecision.allowed;
      },
    );
    Future<NormalUploadBacklog> backlog() => readNormalUploadBacklog(
      db: f.store.db, namespace: f.scope.projectNamespace,
      local: f.scope.localDatasetId, context: f.context, owner: f.scope.ownerId,
    );
    final before = await backlog();
    final uploader = CommunityUploader(
      sharing: sharing, gate: legacy.FakeGate(), tokens: legacy.FakeTokens(),
      appMode: () async => AppMode.standalone, supabaseUrl: api.origin,
      publishableKey: 'synthetic', clientVersion: '2.7.5',
      openStore: () async => f.store,
      sleep: (duration) async { elapsed += duration; },
      openV3RuntimeForTest: (sharing, participation) async {
        opened++;
        return V3AppRuntime.forTesting(
          auth: auth, identity: (owner: f.scope.ownerId, loginEpoch: 'work-log-scope'),
          client: client, api: api, store: f.store, sharing: sharing,
          participation: participation,
          testUploadSession: () async => wire.issued(overrides: {
            'dataset_key': f.context['dataset_key'],
            'connection_id': f.context['connection_id'],
            'writer_epoch': f.context['writer_epoch'],
          }),
        );
      },
    );
    final result = await uploader.drainFreshUpload('realtime');
    final after = await backlog();
    final acked = f.server.originals.length;
    final receipts = after.completed - before.completed;
    final publishedReceipts = (await f.state.entries('receipt:')).values
        .where((row) => row['_validated'] == true && row['state'] == 'published')
        .length;
    expect(receipts, publishedReceipts);
    expect(before.pending - after.pending, receipts + after.serverProcessing);
    expect(after.serverProcessing, acked - receipts);
    final perMinute = (acked + receipts) * 60000 / elapsed.inMilliseconds;
    // Use the same clock and ledger for each mutation / performance comparison.
    // ignore: avoid_print
    print(
      'R2 performance elapsedMs=${elapsed.inMilliseconds} acked=$acked '
      'receipts=$receipts pending=${after.pending} starts=$opened refreshes=$refreshes '
      'firstPrepared=$firstSendPreparations panels=$panelReads workers=$workers '
      'statusReads=$workerStatusReads outcome=${result.result}/${result.errorCode} '
      'perMinute=${perMinute.toStringAsFixed(2)}',
    );
    expect(result.madeV3Progress, isTrue, reason: logs.skip(logs.length > 45 ? logs.length - 45 : 0).join('\n'));
    expect(elapsed, greaterThan(const Duration(seconds: 180)));
    expect(opened, greaterThanOrEqualTo(4));
    expect(panelReads, greaterThan(0));
    expect(workers, greaterThanOrEqualTo(6));
    expect(workerStatusReads, 0);
    expect(await f.store.meta(statusVerificationKey), initialStamp);
    expect(refreshes, greaterThanOrEqualTo(3));
    expect(firstSendPreparations, 1);
    expect(f.server.sent, hasLength(acked));
    expect(receipts, greaterThan(0));
    // The eager, tail-only runner measures 5.51 on the same fixture clock.
    expect(perMinute, greaterThan(5.51 * 1.5));
    expect(f.server.receiptCalls, greaterThanOrEqualTo(3));
    expect(logs.where((line) => line.contains('manifest_busy_upload_lease')), isEmpty);
    expect(logs.where((line) =>
      line.contains('"phase":"acknowledgeSettlements"') && line.contains('"stage":"error"')), isEmpty);
    final settlements = await f.state.entries('settlement:');
    expect(settlements, hasLength(acked));
    final delivered = await f.store.db.query('v3_source_queue', where: "delivery='delivered'");
    expect(delivered.length, greaterThanOrEqualTo(receipts));
  }, timeout: const Timeout(Duration(minutes: 4)));

  for (final hold in ['none', 'denied', 'scope_changed', 'inherited']) {
    test(
      'upload coordinator releases its lease before status renewal ($hold)',
      () async {
        final originalAuth = CommunityAuthService.instance;
        CommunityAuthService.instance = auth;
        CommunityUploader.stagingBranchForTest = true;
        addTearDown(() {
          CommunityAuthService.instance = originalAuth;
          CommunityUploader.stagingBranchForTest = null;
          CommunityUploader.v3RuntimeUploadForTest = null;
        });
        await f.store.releaseLease('upload', 'synthetic-lease');
        final prefs = await SharedPreferences.getInstance();
        await prefs.setBool(AppPrefsKeys.sharingSelected, true);
        var checks = 0;
        var slices = 0;
        final sharing = SharingStatusService(
          serverCheck: () async => SharingServerDecision.allowed,
          uploadFreshness: (age, refresh) async {
            expect(age, const Duration(seconds: 35));
            expect(refresh, isTrue);
            expect(AuthExecutionContext.current, isNull);
            expect(await f.store.leaseRow('upload'), isNull);
            checks++;
            return checks > 1 && hold == 'denied'
                ? SharingServerDecision.denied
                : SharingServerDecision.allowed;
          },
        );
        CommunityUploader.v3RuntimeUploadForTest = (_, _, _, _, _) async {
          expect(await f.store.leaseRow('upload'), isNotNull);
          slices++;
          if (slices == 1) throw const AuthFreshSharingRequired();
          return {
            for (final key in [
              'sent',
              'acked',
              'blocked',
              'waiting',
              'published',
              'not_public',
            ])
              key: 0,
          };
        };
        final uploader = CommunityUploader(
          sharing: sharing,
          gate: legacy.FakeGate(),
          tokens: legacy.FakeTokens(),
          appMode: () async => AppMode.standalone,
          supabaseUrl: api.origin,
          publishableKey: 'synthetic',
          clientVersion: '2.7.5',
          openStore: () async => f.store,
          sleep: (_) async {
            expect(await f.store.leaseRow('upload'), isNull);
            if (hold == 'scope_changed') {
              await f.store.setMeta('work_generation', '44');
            }
          },
        );
        Future<UploadRunResult> run() =>
            uploader.requestCommunityUpload('realtime');
        final result = hold == 'inherited'
            ? await AuthExecutionContext.run(units.port, (_) => run())
            : await run();
        expect(await f.store.leaseRow('upload'), isNull);
        expect(slices, hold == 'none' ? 2 : 1);
        expect(checks, switch (hold) {
          'inherited' => 0,
          'scope_changed' => 1,
          _ => 2,
        });
        expect(result.result, switch (hold) {
          'none' => 'no_pending', // 빈 outcome 은 보낼 자료가 없던 실행이다
          'inherited' => 'more_pending',
          _ => 'blocked_gate',
        });
        expect(result.retrySharingGate, isFalse);
      },
    );
  }

  test('V3 returns its unit for a status hold recorded after attestation starts', () async {
    await f.seed(1);
    await f.observe(1, 'synthetic observation for held status');
    final prefs = await SharedPreferences.getInstance();
    final evidence = AccessEvidence(f.store, prefs);
    final binding = AccessBinding(
      namespace: f.scope.projectNamespace,
      owner: f.context['contributor_fingerprint'] as String,
      memberKey: 'synthetic-member',
      dataset: f.context['dataset_key'] as String,
      local: await f.store.localDatasetId(),
      database: (await f.store.meta('db_incarnation'))!,
      login: 'original-login-instance',
      configuration: 0,
      context: (await f.store.context())!,
    );
    Future<void> confirmWriter() async {
      expect(await evidence.confirm(
        binding, await evidence.begin(), DateTime.now(),
        current: () async => true, uploadVerified: true, liveStatus: true,
      ), isTrue);
      expect(await f.store.meta(statusVerificationKey), startsWith('confirmed:'));
    }
    await confirmWriter();
    final sessionScope = {'dataset_key': f.context['dataset_key']};
    heldAttestationMethod = 'sign';
    final work = upload(runtime(sessionScope: sessionScope));
    final stopped = expectLater(
      work,
      throwsA(isA<AuthFreshSharingRequired>()),
    );
    try {
      await Future.any<void>([attestationCalled.future, stopped]);
      expect(attestationCalled.isCompleted, isTrue);
      expect(units.started, 1);
      expect(units.ended, 0);
      expect(routes, isNot(contains('community-ingest-v3')));
      expect(await evidence.markStatusUnknown(await evidence.begin()), isNotNull);
      expect(await hasPendingStatusVerification(f.store.db), isTrue);
    } finally {
      heldAttestationMethod = null;
      releaseAttestation.complete();
      await stopped;
    }
    expect(units.started, units.ended);
    expect(units.port.open, 0);
    expect(routes, isNot(contains('community-ingest-v3')));
    expect(f.server.sent, isEmpty);

    await confirmWriter();
    expect((await upload(runtime(sessionScope: sessionScope)))['acked'], 1);
    expect(routes.where((route) => route == 'community-ingest-v3'), hasLength(1));
    expect(f.server.sent, hasLength(1));
    expect(units.started, 2);
    expect(units.started, units.ended);
  });

  test('an independent attempt reports V3 admission busy before HTTP', () async {
    final lines = captureStalls();
    await f.store.acquireLease('personal_sync', 'active-owner', const Duration(minutes: 5));
    await expectLater(
      upload(runtime()),
      throwsA(isA<V3Failure>().having((e) => e.code, 'code', 'normal_admission_busy')),
    );
    expectStall(lines, 'v3Admission', 'normal_admission_busy');
    expect(actual, 0);
  });

  test('a stale collector permit reports SQL participation before HTTP', () async {
    final lines = captureStalls();
    final permit = await SyncOperationAdmission.runPersonal(
      () async => SyncOperationAdmission.issueSqlParticipation(),
      null,
      openStore: () async => f.store,
    );
    expect(permit, isNotNull);
    await expectLater(upload(runtime(participation: permit!)), throwsStateError);
    expectStall(lines, 'sqlParticipation', 'sync_participation_ended');
    expect(actual, 0);
  });

  test('missing native provider fails closed before session or HTTP', () async {
    final lines = captureStalls();
    AuthCommitFenceBindings.businessUnits = null;
    await expectLater(
      upload(runtime()),
      throwsA(
        isA<V3Failure>().having(
          (e) => e.code,
          'code',
          'native_execution_unavailable',
        ),
      ),
    );
    expectStall(lines, 'nativeEntry', 'native_execution_unavailable');
    expect(actual, 0);
    expect(sequence, 0);
  });
  test(
    'normal runtime supplies original Cloud writer for expired probe SQL and actual JSON response',
    () async {
      final cloud = _CloudAdmissions(
        f.store,
        'https://example.supabase.co',
        now: () => f.now,
      );
      CloudAvailability.shared = cloud;
      await cloud.failed(statusCode: 503, retryAfterSeconds: 60);
      f.now = f.now.add(const Duration(hours: 1));
      await f.seed(1);
      await f.observe(1, 'cloud-scope-json');
      final result = await upload(runtime());
      expect(result['published'], 1);
      expect(f.server.sent.length, 1);
      expect(await cloud.coolingDown(), false);
      expect(await f.store.leaseRow('${cloud.key}:probe'), isNull);
      expect(units.started, 1);
      expect(units.ended, 1);
      expect(units.port.begin, units.port.end);
      expect(units.port.open, 0);
      expect(
        cloud.modes.any(
          (entry) => entry.$1.endsWith('/community-account/status'),
        ),
        true,
      );
      for (final entry in cloud.modes) {
        expect(
          entry.$2,
          CloudWriteRequirement.normalV3,
          reason:
              'every Cloud SQL route inside normal runtime is explicitly normal: ${entry.$1}',
        );
      }
    },
  );
  test(
    'normal runtime hold blocks ownership preparation raw HTTP and budget before JSON',
    () async {
      final cloud = CloudAvailability(
        f.store,
        'https://example.supabase.co',
        now: () => f.now,
      );
      CloudAvailability.shared = cloud;
      await cloud.failed(statusCode: 503);
      await f.seed(1);
      await f.observe(1, 'held-normal-json');
      final journal = await f.store.db.query('source_journal');
      Map<String, int>? outcome;
      V3Failure? refusal;
      try {
        outcome = await upload(runtime());
      } on V3Failure catch (error) {
        refusal = error;
      }
      expect(refusal?.code, anyOf(isNull, 'cloud_cooldown'));
      if (outcome != null) {
        expect(outcome['sent'], 0);
        expect(outcome['waiting'], 1);
      }
      expect(actual, 0, reason: 'ownership preparation is normal traffic too');
      expect(budgetCalls, 0);
      expect(sequence, 0);
      expect(f.server.sent, isEmpty);
      expect(await f.store.db.query('source_journal'), journal);
      expect(units.started, 1);
      expect(units.ended, 1);
    },
  );
  test(
    'normal runtime journal to actual HTTP and terminal receipt uses original common unit',
    () async {
      await f.seed(1);
      await f.observe(1, 'current-json');
      final outcome = await upload(runtime());
      expect(outcome['acked'], 1);
      expect(outcome['published'], 1);
      expect(units.started, 1);
      expect(units.ended, 1);
      expect(units.port.begin, greaterThan(0));
      expect(units.port.begin, units.port.end);
      expect(f.server.sent, hasLength(1));
      final event = ((f.server.sent.single['events'] as List).single as Map);
      final snapshot = (await f.source.load(f.id(1))).snapshot!;
      expect(
        (event['raw'] as Map)['sha256'],
        (snapshot['raw'] as Map)['sha256'],
      );
      expect(event['supplement_sha256'], snapshot['supplement_sha256']);
      expect(
        (await f.state.read('receipt:${event['event_id']}'))!['_validated'],
        isTrue,
      );
      expect(routes, contains('community-ingest-v3'));
      expect(actual, greaterThan(1));
      expect(
        (await f.store.leaseRow('personal_sync'))?['owner'],
        expectedCollector,
      );
    },
  );
  testWidgets('map share panel follows storage after manifest recovery', (
    tester,
  ) async {
    final previous = CommunityAuthService.instance;
    CommunityAuthService.instance = auth;
    CommunityUploader.stagingBranchForTest = true;
    addTearDown(() {
      CommunityAuthService.instance = previous;
      CommunityUploader.stagingBranchForTest = null;
    });
    final reader = CommunityUploader(
      sharing: f.sharing,
      gate: legacy.FakeGate(),
      tokens: legacy.FakeTokens(),
      appMode: () async => AppMode.standalone,
      supabaseUrl: api.origin,
      publishableKey: 'synthetic',
      clientVersion: '2.7.6',
      openStore: () async => f.store,
    );
    final controller = CommunityUploadController(onFailure: (e, _) => throw e);
    addTearDown(controller.stop);
    var reachable = false;
    final manifestClient = CommunityIngestClient(
      supabaseUrl: api.origin,
      publishableKey: 'synthetic',
      httpClient: MockClient((request) async {
        expect(request.url.path, '/functions/v1/community-ingest/manifest');
        if (!reachable) return http.Response('', 404);
        return http.Response(
          jsonEncode({
            'protocol': 1,
            'total': 0,
            'manifest_token': '1',
            'key_prefixes': [],
            'dataset_key': f.context['dataset_key'],
            'writer_epoch': f.context['writer_epoch'],
          }),
          200,
        );
      }),
    );
    addTearDown(manifestClient.close);
    const run = 'synthetic-backfill';
    final backend = _BackfillReceiptBackend(f);
    final items = SqliteBackfillItems(f.store, backend.check);
    Future<CommunityPanelData> panel() async {
      final status = await reader.uploadStatus();
      return CommunityPanelData(
        clientMode: false,
        rawBackfill: await RawBackfillRuntime.status(f.store),
        pending: status.pending,
        blocked: status.blocked,
        lastCentralAckAt: status.lastCentralAckAt,
      );
    }

    final before = await tester.runAsync(() async {
      await f.seed(1);
      final observation = await f.observe(1, 'current-json');
      await backend.scope();
      await items.reset(run, {
        f.id(1): {
          'state': 'queued',
          'eligible': true,
          'event_id': observation.eventId!,
        },
      });
      // An independent backfill pause can coexist with manifest preparation
      // failure. The manifest request itself does not write the backfill marker.
      await f.store.setMeta(
        'raw_backfill',
        jsonEncode({
          ...backend.activeScope!,
          'run_id': run,
          'phase': 'uploading',
          'state': 'paused',
          'reason': 'sync_busy',
          'next_attempt_at': 0,
          'listing_complete': true,
        }),
      );
      controller.start(
        () async => _RuntimeUploader(() => upload(runtime())),
        sharing: f.sharing,
        prepareSharing: () async {
          final result = await manifestClient.fetchManifestPage(
            'synthetic',
            f.context['connection_id'] as String,
          );
          expect(result.httpStatus, reachable ? 200 : 404);
          return result;
        },
      );
      await controller.idle();
      expect(f.server.sent, isEmpty);
      return panel();
    });
    if (before == null) return; // runAsync already reported the exception.
    await pumpPanel(tester, before);
    expect(find.text('보내기 대기 1건'), findsOneWidget);
    expect(find.text('동기화 중이라 잠시 기다려요'), findsNothing);
    expect(
      find.text('이전 신고 내용 확인: 신고 내용 확인을 잠시 멈췄어요'),
      findsOneWidget,
    );
    expect(find.textContaining('마지막 저장 확인'), findsNothing);

    final after = await tester.runAsync(() async {
      reachable = true;
      controller.wake('recovery');
      await controller.idle();
      expect(f.server.sent, hasLength(1));
      expect(
        await f.store.meta('v3_status:${f.context['contributor_fingerprint']}'),
        isNull,
      );
      final during = await reader.uploadStatus();
      expect(during.stored, 1);
      final event = (f.server.sent.single['events'] as List).single as Map;
      final tracking = (await f.state.read('tracking:${event['event_id']}'))!;
      final confirmedAt = DateTime.fromMillisecondsSinceEpoch(
        tracking['finalized_at_ms'] as int,
        isUtc: true,
      );
      expect(during.lastCentralAckAt, isoUtc(confirmedAt));
      final marker = await RawBackfill(
        load: () => RawBackfillRuntime.status(f.store),
        save: (marker, _) =>
            f.store.setMeta('raw_backfill', jsonEncode(marker)),
        backend: backend,
        items: items,
      ).run();
      expect(marker?['state'], 'done');
      expect(marker?['stats']['sent'], 1);
      return panel();
    });
    if (after == null) return;
    await tester.pumpWidget(const SizedBox.shrink());
    await pumpPanel(tester, after);
    expect(find.text('보내기 대기 없음'), findsOneWidget);
    expect(find.text('보내기 대기 0건'), findsOneWidget);
    expect(find.textContaining('마지막 저장 확인'), findsOneWidget);
    expect(find.textContaining('보내지 못했어요'), findsNothing);
    expect(find.text('신고 내용 다시 보내기'), findsNothing);
    expect(find.text('동기화 중이라 잠시 기다려요'), findsNothing);
  });
  test(
    'next government response is held while prior saved JSON obtains actual ACK and receipt',
    () async {
      await f.seed(1);
      final controller = CommunityUploadController();
      addTearDown(controller.stop);
      addTearDown(() {
        CommunityUploadHooks.wakeParticipatingUpload = null;
        CommunityUploadHooks.prepareCollectionUploadPump = null;
      });
      final acked = Completer<void>(), governmentNext = Completer<void>();
      controller.start(
        () async => _RuntimeUploader(() => upload(runtime())),
        sharing: f.sharing,
        buildParticipating: (permit) async => _RuntimeUploader(() async {
          final outcome = await upload(runtime(participation: permit));
          if (outcome['acked'] == 1 && !acked.isCompleted) acked.complete();
          return outcome;
        }),
      );
      await controller.idle();
      CommunityUploadHooks.wakeParticipatingUpload =
          controller.wakeWithParticipation;
      var collectorEnded = false;
      final collecting = SyncOperationAdmission.runPersonal(
        () => SyncEngine.withCollectionUploadPump(sharing: personalOnlyInTest, () async {
          expectedCollector =
              (await f.store.leaseRow('personal_sync'))!['owner'] as String;
          await f.observe(1, 'new-json');
          await SyncEngine.finishCollectionUpload(isRebuild: true);
          await governmentNext.future;
        }),
        null,
        openStore: () async => f.store,
      ).whenComplete(() => collectorEnded = true);
      await acked.future;
      expect(collectorEnded, isFalse);
      expect(f.server.sent, hasLength(1));
      final event = ((f.server.sent.single['events'] as List).single as Map);
      expect(
        (await f.state.read('receipt:${event['event_id']}'))!['state'],
        'published',
      );
      expect(
        (await f.store.leaseRow('personal_sync'))!['owner'],
        expectedCollector,
      );
      governmentNext.complete();
      await collecting;
      await controller.idle();
      expectedCollector = null;
      expect(units.port.open, 0);
    },
  );
  test(
    'shared raw HTTP is held while the next personal save proceeds under the unchanged collector lease',
    () async {
      await f.seed(2);
      final controller = CommunityUploadController();
      addTearDown(controller.stop);
      addTearDown(() {
        CommunityUploadHooks.wakeParticipatingUpload = null;
        CommunityUploadHooks.prepareCollectionUploadPump = null;
      });
      controller.start(
        () async => _RuntimeUploader(() => upload(runtime())),
        sharing: f.sharing,
        buildParticipating: (permit) async =>
            _RuntimeUploader(() => upload(runtime(participation: permit))),
      );
      await controller.idle();
      CommunityUploadHooks.wakeParticipatingUpload =
          controller.wakeWithParticipation;
      holdRaw = Completer<void>();
      final storedSecond = Completer<void>(),
          governmentNext = Completer<void>();
      final collecting = SyncOperationAdmission.runPersonal(
        () => SyncEngine.withCollectionUploadPump(sharing: personalOnlyInTest, () async {
          final lease = (await f.store.leaseRow('personal_sync'))!;
          expectedCollector = lease['owner'] as String;
          await f.observe(1, 'first');
          await SyncEngine.finishCollectionUpload(isRebuild: true);
          await rawStarted.future;
          await f.observe(2, 'second');
          await SyncEngine.finishCollectionUpload(isRebuild: true);
          expect(await f.store.leaseRow('personal_sync'), lease);
          expect(units.port.open, 0);
          storedSecond.complete();
          await governmentNext.future;
        }),
        null,
        openStore: () async => f.store,
      );
      await storedSecond.future;
      expect((await f.source.load(f.id(2))).snapshot, isNotNull);
      expect(f.server.sent, hasLength(1));
      holdRaw!.complete();
      await controller.idle();
      expect(f.server.sent, hasLength(2));
      governmentNext.complete();
      await collecting;
      expectedCollector = null;
      expect(units.port.open, 0);
    },
  );
  for (final cut in [
    'seal',
    'work-revision',
    'access-revision',
    'binding',
    'db-incarnation',
    'auth-generation',
  ]) {
    test(
      'late actual runtime ACK after $cut cannot write; immutable batch remains for recovery',
      () async {
        await f.seed(1);
        final errors = <Object>[];
        final controller = CommunityUploadController(
          onFailure: (e, s) => errors.add(e),
        );
        addTearDown(controller.stop);
        addTearDown(() {
          CommunityUploadHooks.wakeParticipatingUpload = null;
          CommunityUploadHooks.prepareCollectionUploadPump = null;
        });
        controller.start(
          () async => _RuntimeUploader(() => upload(runtime())),
          sharing: f.sharing,
          buildParticipating: (permit) async =>
              _RuntimeUploader(() => upload(runtime(participation: permit))),
        );
        await controller.idle();
        CommunityUploadHooks.wakeParticipatingUpload =
            controller.wakeWithParticipation;
        holdRaw = Completer<void>();
        final governmentNext = Completer<void>();
        final collecting = SyncOperationAdmission.runPersonal(
          () => SyncEngine.withCollectionUploadPump(sharing: personalOnlyInTest, () async {
            expectedCollector =
                (await f.store.leaseRow('personal_sync'))!['owner'] as String;
            await f.observe(1, 'one-accepted-body');
            await SyncEngine.finishCollectionUpload(isRebuild: true);
            await governmentNext.future;
          }),
          null,
          openStore: () async => f.store,
        );
        await rawStarted.future;
        final original = f.server.sent.single;
        final id = ((original['events'] as List).single as Map)['event_id'];
        expect(await f.state.read('batch:$id'), original);
        if (cut == 'seal') {
          governmentNext.complete();
          await collecting;
          expectedCollector = null;
        }
        if (cut == 'work-revision') {
          await f.store.setMeta('work_generation', '1');
        }
        if (cut == 'access-revision') {
          await f.store.setMeta('access_explicit_denial_v1', 'consent_revoked');
          await f.store.setMeta('access_denial_revision_v1', '1');
        }
        if (cut == 'binding') {
          await f.store.setContext({
            ...f.context,
            'connection_id': '77777777-7777-4777-8777-777777777777',
            'writer_epoch': 8,
          });
        }
        if (cut == 'db-incarnation') {
          await f.store.setMeta('db_incarnation', 'db-2');
        }
        if (cut == 'auth-generation') {
          await f.store.db.update('auth_authority', {
            'auth_generation': 2,
          }, where: 'id=1');
        }
        holdRaw!.complete();
        await controller.idle();
        expect(errors, isNotEmpty);
        expect(await f.state.read('batch:$id'), original);
        expect(await f.state.read('ack:$id'), isNull);
        expect(await f.state.read('tracking:$id'), isNull);
        expect(await f.state.entries('settlement:'), isEmpty);
        expect(units.port.open, 0);
        if (!governmentNext.isCompleted) {
          governmentNext.complete();
          await collecting;
          expectedCollector = null;
        }
        if (cut == 'seal') {
          // A later independent attempt is allowed only after the original owner
          // ended. It replays the retained exact request, not a replacement UUID.
          holdRaw = null;
          controller.wake('recovery');
          await controller.idle();
          expect(f.server.sent, hasLength(2));
          expect(f.server.sent.last, original);
          expect(
            f.server.originals,
            hasLength(1),
            reason: 'one server-side event effect',
          );
          expect((await f.state.read('receipt:$id'))!['state'], 'published');
        }
      },
    );
  }

  test(
    'Android restart installs auth after sharing assembly and sends the saved queue',
    () async {
      const officialAccount = 'synthetic-official';
      const login = 'original-login-instance';
      const dbUuid = AuthProductRestartFixture.dbUuid;
      // The fixture's first native bind also uses the engine broker. Give it
      // a fresh transport before starting either of its two host processes.
      OwnershipBroker.resetEngineForTest();
      addTearDown(OwnershipBroker.resetEngineForTest);
      final native = await AuthProductRestartFixture.create(androidChannel: true);
      addTearDown(native.dispose);
      await f.store.setMeta('db_incarnation', dbUuid);
      await f.store.db.update('auth_authority', {'db_incarnation': dbUuid});
      f.context['dataset_key'] = datasetKeyForOfficialId(officialAccount);
      f.context['policy_version'] = '2026-09-28.1';
      await f.bind();
      await f.seed(1);
      await f.observe(1, 'saved while the previous app process was alive');

      final path = f.store.path;
      final scopeRoot = f.store.creationScopeRoot;
      await CommunityStore.closeForTest(path);
      await native.restartHostProcess();
      f.store = await CommunityStore.open(path: path, scopeRoot: scopeRoot);
      expect(await f.store.db.query('source_journal'), hasLength(1));
      expect(f.server.sent, isEmpty);

      OwnershipBroker.resetEngineForTest();
      AuthControlSharing.unbind();
      SharingScope.resetForTest();
      CommunityAssembly.resetForTest();
      AuthCommitFenceBindings.businessUnits = null;
      AuthCommitFenceBindings.sessionTransitions = null;
      AuthControlWiring.invoker = native.invoke;
      registerM1fAuthProduct(openStore: () async => f.store);
      final oldManifest = CommunityUploadHooks.refreshServerCompleted;
      addTearDown(() {
        AuthCommitFenceBindings.businessUnits = null;
        AuthCommitFenceBindings.sessionTransitions = null;
        AuthCommitFenceBindings.productBootstrap = null;
        AuthControlWiring.invoker = null;
        AuthControlSharing.unbind();
        SharingScope.resetForTest();
        CommunityAssembly.resetForTest();
        CommunityUploadHooks.refreshServerCompleted = oldManifest;
        CommunityUploadController.instance.stop();
      });

      const storage = FlutterSecureStorage();
      FlutterSecureStorage.setMockInitialValues({
        CommunityAuthService.sessionKey: jsonEncode({
          'user_id': NormalSourceFixture.owner,
          'login_instance': login,
          'state': 'active',
          'access_token': 'synthetic-access',
          'refresh_token': 'synthetic-refresh',
          'expires_at': 4102444800,
          'kakao_id': '901234',
          'connected_at': DateTime.now().toUtc()
              .subtract(const Duration(hours: 1)).toIso8601String(),
        }),
        CommunityGate.connectionStorageKey: jsonEncode(f.context),
      });
      final restored = CommunityAuthService(
        config: testAuthConfig(),
        storage: storage,
        client: MockClient((_) async => throw StateError('unexpected OAuth request')),
      );
      final status = statusJson(
        fingerprint: f.context['contributor_fingerprint'] as String,
      );
      status['consent'] = {
        ...(status['consent'] as Map),
        'grant_id': f.context['consent_grant_id'],
      };
      status['ingest'] = {
        'contracts': [2, 3],
        'raw_policy_version': '2026-09-28.1',
      };
      status['connection'] = {
        'status': 'active',
        'bound_to_current_session': true,
        'connection_id': f.context['connection_id'],
        'writer_epoch': f.context['writer_epoch'],
      };
      final account = FakeAccountServer(status: () => status);
      final gate = CommunityGate(
        auth: restored,
        store: f.store,
        config: testAuthConfig(),
        accountClient: account.accountClient(),
        configStatus: () => 'ok',
        appMode: () => 'standalone',
        officialAccountId: () async => officialAccount,
        checkDataOwner: ownerOk,
      );
      addTearDown(gate.dispose);
      final lines = <String>[];
      RuntimeDiagnostics.sink = lines.add;
      addTearDown(() => RuntimeDiagnostics.sink = null);

      final assembling = CommunityAssembly.assembleSharing(store: f.store, gate: gate);
      CommunityUploadHooks.refreshServerCompleted = () async => true;
      await assembling;

      expect(AuthCommitFenceBindings.businessUnits, isA<M1fAuthBusinessUnits>());
      expect(restored.state.value.phase, CommunityAccountPhase.connected);
      expect(
        lines.where((line) =>
          line.contains('"event":"authInstall"') && line.contains('"code":"installed"')),
        hasLength(1),
      );
      expect(lines.any((line) => line.contains('"code":"sharing_status_unavailable"')), isFalse);
      expect((await gate.requireFresh()).canEnter, isTrue);
      f.sharing = SharingScope.service!;

      final identity = (await restored.workLogIdentity())!;
      final result = await upload(V3AppRuntime.forTesting(
        auth: restored,
        identity: identity,
        client: client,
        api: api,
        store: f.store,
        sharing: f.sharing,
        testUploadSession: () async => wire.issued(
          overrides: {'dataset_key': f.context['dataset_key']},
        ),
      ));
      expect(result['acked'], 1, reason: 'counts=$result routes=$routes');
      expect(f.server.sent, hasLength(1));
      expect(await f.store.leaseRow('personal_sync'), isNull);
    },
    skip: Platform.environment['SR_CONTROL_RECOVERY_HOST'] == null
        ? 'requires actual Android channel host'
        : false,
    timeout: const Timeout(Duration(minutes: 3)),
  );


  for (final (cold, writerChanged, hold) in [
    (false, false, null),
    (true, false, null),
    (false, false, 'R1'),
    (true, false, 'R1'),
    (false, true, null),
    (true, false, 'reset pending'),
    (true, false, 'different D'),
    (true, false, 'recovery in progress'),
    (true, false, 'unbound'),
    (true, false, 'D changed at verification'),
  ]) {
    test(
      'Android upload worker uses its own bound units (cold=$cold, writerChanged=$writerChanged, hold=$hold)',
      () async {
        const official = 'synthetic-official';
        const member = '901234';
        const login = 'original-login-instance';
        final dbUuid = CommunityCreationReceipt.parse(
          await f.store.meta('creation_receipt'),
        )!.dbUuid!;
        await f.store.setMeta('db_incarnation', dbUuid);
        await f.store.db.update('auth_authority', {'db_incarnation': dbUuid});
        // R1: a pre-4.9 file has neither the external creation record nor a
        // receipt. The same bound database must still supply its worker units.
        if (hold == 'R1') {
          final canonical = await CreationScopeRecord.canonicalize(
            f.store.path,
          );
          final record = await CreationScopeRecord.fileFor(
            canonical,
            scopeRoot: f.store.creationScopeRoot,
          );
          if (await record.exists()) await record.delete();
          await f.store.db.delete(
            'meta',
            where: 'key = ?',
            whereArgs: ['creation_receipt'],
          );
        }
        final refusal = hold != null && hold != 'R1';
        f.context.addAll({
          'dataset_key': datasetKeyForOfficialId(official),
          'policy_version': '2026-09-28.1',
          'consent_text_sha256': fakePolicyHash,
        });
        await f.bind();
        await f.seed(1);
        await f.observe(1, 'collected before the worker started');
        // The fixture's seed lease must not look like another running uploader.
        await f.store.releaseLease('upload', 'synthetic-lease');
        await LocalDbService.setMeta(LocalDbService.kakaoMemberMetaKey, member);
        SharedPreferences.setMockInitialValues({
          AppPrefsKeys.appMode: 'standalone',
          AppPrefsKeys.standaloneUsername: official,
          AppPrefsKeys.sharingSelected: true,
          AppPrefsKeys.secureStorageV11Initialized: true,
        });
        const storage = FlutterSecureStorage();
        FlutterSecureStorage.setMockInitialValues({
          CommunityAuthService.sessionKey: jsonEncode({
            'user_id': NormalSourceFixture.owner,
            'login_instance': login,
            'state': 'active',
            'access_token': 'synthetic-access',
            'refresh_token': 'synthetic-refresh',
            'expires_at': 4102444800,
            'kakao_id': member,
            'connected_at': DateTime.now().subtract(const Duration(hours: 1))
                .toUtc().toIso8601String(),
          }),
          CommunityGate.connectionStorageKey: jsonEncode(f.context),
        });
        final original = CommunityAuthService.instance;
        final workerAuth = CommunityAuthService(
          config: testAuthConfig(),
          storage: storage,
          client: MockClient((_) async => throw StateError('unexpected OAuth request')),
        );
        CommunityAuthService.instance = workerAuth;
        final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        final reservations = <MethodCall>[];
        messenger.setMockMethodCallHandler(NativeWorkScheduler.channel, (call) async {
          switch (call.method) {
            case 'scheduleWork':
              reservations.add(call);
              return {'registered': true};
            case 'nextSequence':
              expect(AuthExecutionContext.current, isNotNull);
              return ++sequence;
            case 'sign':
              expect(AuthExecutionContext.current, isNotNull);
              return Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]);
          }
          throw MissingPluginException();
        });
        addTearDown(() {
          CommunityAuthService.instance = original;
          messenger.setMockMethodCallHandler(NativeWorkScheduler.channel, null);
          AuthControlWiring.invoker = null;
          AuthControlSharing.unbind();
          AuthCommitFenceBindings.businessUnits = null;
          AuthCommitFenceBindings.sessionTransitions = null;
          AuthCommitFenceBindings.productBootstrap = null;
          SharingScope.resetForTest();
          OwnershipBroker.resetEngineForTest();
        });

        OwnershipBroker.resetEngineForTest();
        final otherD = '40000000-0000-4000-8000-000000000009';
        final boundD = switch (hold) {
          'different D' => otherD,
          'unbound' => null,
          _ => dbUuid,
        };
        final native = await AuthProductRestartFixture.create(
          androidChannel: true, database: boundD ?? dbUuid, bind: boundD != null,
        );
        addTearDown(native.dispose);
        final front = await native.hostCommand({'op': 'snapshot'});
        if (cold) {
          await native.restartHostProcess();
        } else {
          final detached = await native.hostCommand({'op': 'detach'});
          expect(detached['sessionDetached'], isTrue);
        }
        final worker = await native.hostCommand({
          'op': 'new_session', 'kind': 'worker', 'task': communityPeriodicTaskName,
        });
        expect(worker['hostPid'] == front['hostPid'], !cold);
        await native.hostCommand({'op': 'worker.ready'});
        OwnershipBroker.resetEngineForTest();
        AuthControlSharing.unbind();
        SharingScope.resetForTest();
        AuthCommitFenceBindings.businessUnits = null;
        AuthCommitFenceBindings.sessionTransitions = null;
        final observation = CampaignControlClient(
          native.invoke, newRequestId: controlV2NewNonce, broker: OwnershipBroker(),
        );
        if (refusal) {
          final initial = await observation.status();
          expect(initial.code, 'Recovering');
          expect(initial.data['boundDbUuid'], boundD);
        }
        final nativeCommands = native.staged.keys.toSet();
        int stagedDuringWorker(String command) => native.staged.entries.where(
          (entry) =>
              !nativeCommands.contains(entry.key) &&
              entry.value['business'] == command,
        ).length;
        var changedObservation = false;
        AuthControlWiring.invoker = (method, args) async {
          final reply = await native.invoke(method, args);
          if (hold == 'recovery in progress' &&
              method == 'recoverControl' && args['action'] == 'observe') {
            expect(reply?['state'], 'idle');
            changedObservation = true;
            return {
              ...reply!,
              'state': 'recovering',
              'phase': 'awaiting_pending',
              'origin': 'verified_control_only',
              'recoveryId': controlV2NewNonce(),
              'candidateEpoch': controlV2NewNonce(),
              'challenge': controlV2NewNonce(),
              'recoveryConsumerOwner': controlV2NewNonce(),
              'sourceCheckId': controlV2NewNonce(),
            };
          }
          if (hold == 'D changed at verification' && method == 'status' &&
              !changedObservation && stagedDuringWorker('beginBootstrap') == 1) {
            expect(reply?['code'], 'Recovering');
            changedObservation = true;
            return {...reply!, 'boundDbUuid': otherD};
          }
          return reply;
        };
        registerM1fAuthProduct(openStore: () => throw StateError('broad bootstrap'));
        final status = statusJson(
          fingerprint: f.context['contributor_fingerprint'] as String,
          grantId: f.context['consent_grant_id'] as String,
        )
          ..['official_account'] = {'dataset_key': f.context['dataset_key']}
          ..['ingest'] = {'contracts': [2, 3], 'raw_policy_version': '2026-09-28.1'}
          ..['connection'] = {
            'status': 'active',
            'bound_to_current_session': true,
            'writer_epoch': f.context['writer_epoch'],
          };
        final account = FakeAccountServer(status: () => status);
        Future<HeadlessGate> verify(CommunityStore store, SharedPreferences prefs) =>
            refreshGateHeadless(
              store,
              prefs: prefs,
              sharing: backgroundPrecheckSharing(store: store),
              config: testAuthConfig(),
              client: account.accountClient(),
            );
        final beforeStatus = native.staged.length;
        await runCommunityStatusTask(openStore: () async => f.store, verifyGate: verify);
        expect(AuthCommitFenceBindings.businessUnits, isNull);
        expect(AuthCommitFenceBindings.sessionTransitions, isNull);
        expect(native.staged, hasLength(beforeStatus), reason: 'no native send work on the status route');
        expect(f.server.sent, isEmpty);
        final identity = (await workerAuth.workLogIdentity())!;
        final legacySnapshot = await resolveUploadRunSnapshot(
          store: f.store, context: (await f.store.activeContext())!,
          owner: identity.owner,
        );
        Future<T> legacyUnit<T>(Future<T> Function(LegacyProductAuthority) body) =>
            LegacyProductAuthority.run(
              store: f.store, auth: workerAuth,
              snapshot: legacySnapshot, identity: identity, body: body,
            );
        await expectLater(
          legacyUnit((_) async => fail('legacy handoff entered without a native provider')),
          throwsA(isA<V3Failure>().having((e) => e.code, 'reason', 'legacy_native_execution_unavailable')),
        );
        if (hold == 'reset pending') {
          native.statusReplies.add((reply) {
            expect(reply['code'], 'Recovering');
            return {...reply, 'resetState': 'InProgress'};
          });
        }
        final journalBefore = await f.store.db.query('source_journal');
        final queueBefore = await f.store.db.query('v3_source_queue');
        final receiptsBefore = await f.store.db.query('v3_client_state', where: "key GLOB 'receipt:*'");
        var protectedCalls = 0;
        final ran = await runCommunityUploadTask(
          communityPeriodicTaskName,
          openStore: () async => f.store,
          verifyGate: verify,
          protectedUpload: (trigger, sharing) async {
            protectedCalls++;
            expect(await f.store.acquireLease(
              'upload', 'synthetic-lease', const Duration(minutes: 2),
            ), isTrue);
            try {
              if (writerChanged) {
                await storage.write(
                  key: CommunityGate.connectionStorageKey,
                  value: jsonEncode({...f.context, 'writer_epoch': 8}),
                );
              }
              final sending = upload(V3AppRuntime.forTesting(
                auth: workerAuth,
                identity: (await workerAuth.workLogIdentity())!,
                client: client,
                api: api,
                store: f.store,
                sharing: sharing,
                testUploadSession: () async => wire.issued(
                  overrides: {'dataset_key': f.context['dataset_key']},
                ),
              ));
              if (writerChanged) {
                await expectLater(sending, throwsA(isA<AuthFenceWait>()));
                return const UploadRunResult(
                  runId: 'worker-run', result: 'blocked_gate', retrySharingGate: true,
                );
              }
              final result = await sending;
              expect(result['acked'], 1, reason: 'counts=$result routes=$routes');
              final engine = (worker['currentSession'] as Map)['engineId'];
              await legacyUnit((authority) async {
                expect(AuthExecutionContext.current?.identity.engineId, engine);
                expect(await authority.atomic(authority.current), isTrue);
              });
              return UploadRunResult(runId: 'worker-run', result: 'sent');
            } finally {
              await f.store.releaseLease('upload', 'synthetic-lease');
            }
          },
          recoveryCheck: (_, {now}) async => false,
        );
        expect(account.statusCalls, 2);
        expect(AuthCommitFenceBindings.businessUnits, isNull);
        expect(AuthCommitFenceBindings.sessionTransitions, isNull);
        expect(protectedCalls, refusal ? 0 : 1);
        expect(f.server.sent, hasLength(refusal || writerChanged ? 0 : 1));
        if (!refusal && !writerChanged) {
          final event = (f.server.sent.single['events'] as List).single as Map;
          final receipts = await f.store.db.query(
            'v3_client_state', where: 'key=?', whereArgs: ["receipt:${event['event_id']}"],
          );
          expect(receipts, hasLength(1));
          expect((jsonDecode(receipts.single['value'] as String) as Map)['_validated'], isTrue);
          expect(await f.store.db.query('v3_source_queue', where: "delivery='pending'"), isEmpty);
        }
        if (refusal || writerChanged) expect(reservations, isNotEmpty);
        expect(account.requests.every((request) => !request.body.contains('"action":"connections"')), isTrue);
        expect(
          stagedDuringWorker('beginBootstrap'),
          cold && (hold == null || hold == 'R1' || hold == 'D changed at verification')
              ? 1
              : 0,
        );
        expect(
          stagedDuringWorker('bootstrapDbVerified'),
          cold && (hold == null || hold == 'R1') ? 1 : 0,
        );
        if (refusal) {
          expect(ran, isFalse);
          expect(await f.store.db.query('source_journal'), journalBefore);
          expect(await f.store.db.query('v3_source_queue'), queueBefore);
          expect(await f.store.db.query('v3_client_state', where: "key GLOB 'receipt:*'"), receiptsBefore);
          final finalStatus = await observation.status();
          expect(finalStatus.data['boundDbUuid'], boundD);
          expect(finalStatus.code, 'Recovering');
          final schedule = await f.store.db.query('schedule_runs');
          expect(schedule.single['state'], 'deferred');
          expect(schedule.single['deferred_reason'],
            hold == 'D changed at verification' ? 'bootstrap_failed' : 'native_Recovering');
          if (hold == 'recovery in progress' || hold == 'D changed at verification') {
            expect(changedObservation, isTrue);
          }
        }
      },
      skip: Platform.environment['SR_CONTROL_RECOVERY_HOST'] == null
          ? 'requires actual Android channel host'
          : false,
      timeout: const Timeout(Duration(minutes: 3)),
    );
  }

  test(
    'a busy lease at the next fresh segment keeps progress as waiting',
    () async {
      final previousAuth = CommunityAuthService.instance;
      CommunityAuthService.instance = auth;
      addTearDown(() => CommunityAuthService.instance = previousAuth);
      CommunityUploader.stagingBranchForTest = true;
      addTearDown(() => CommunityUploader.stagingBranchForTest = null);
      await f.seed(1);
      await f.observe(1, 'segment zero sends one report');
      await f.store.releaseLease('upload', 'synthetic-lease');
      await f.store.setMeta(
        ownershipUploadKey('db-1', f.scope.ownerId),
        jsonEncode(uploadControl),
      );
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(AppPrefsKeys.appMode, AppMode.standalone.name);
      await prefs.setBool(AppPrefsKeys.secureStorageV10Migrated, true);

      final busyUntil = DateTime.now().toUtc().add(const Duration(minutes: 1));
      var entryChecks = 0;
      final sharing = SharingStatusService(
        serverCheck: () async => SharingServerDecision.allowed,
        uploadFreshness: (maxAge, refresh) async {
          if (maxAge == const Duration(seconds: 35)) {
            entryChecks++;
            if (entryChecks > 1) throw HeadlessUploadBusy(busyUntil);
            return SharingServerDecision.allowed;
          }
          // The first segment sends, then yields for a fresh status. The
          // second fresh entry finds the main engine holding the lease.
          if (f.server.sent.isNotEmpty) return SharingServerDecision.unknown;
          return SharingServerDecision.allowed;
        },
      );
      final logs = captureStalls();
      final uploader = CommunityUploader(
        sharing: sharing,
        gate: legacy.FakeGate(),
        tokens: legacy.FakeTokens(),
        appMode: () async => AppMode.standalone,
        supabaseUrl: api.origin,
        publishableKey: 'synthetic',
        clientVersion: '2.7.5',
        openStore: () async => f.store,
        openV3RuntimeForTest: (service, participation) async =>
            V3AppRuntime.forTesting(
              auth: auth,
              identity: (owner: f.scope.ownerId, loginEpoch: 'work-log-scope'),
              client: client,
              api: api,
              store: f.store,
              sharing: service,
              participation: participation,
              testUploadSession: () async => wire.issued(
                overrides: {
                  'dataset_key': f.context['dataset_key'],
                  'connection_id': f.context['connection_id'],
                  'writer_epoch': f.context['writer_epoch'],
                },
              ),
            ),
      );

      final result = await uploader.drainFreshUpload('realtime');
      expect(result.result, 'busy_other_run');
      expect(result.errorCode, 'busy_other_run');
      expect(result.madeV3Progress, isTrue);
      expect(f.server.sent, hasLength(1));
      final ended = logs.where(
        (line) =>
            line.contains('"event":"uploadRun"') &&
            line.contains('"stage":"ended"'),
      );
      expect(
        ended.where(
          (line) =>
              line.contains('"outcome":"waiting"') &&
              line.contains('"reason":"busy_other_run"'),
        ),
        hasLength(1),
      );
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
