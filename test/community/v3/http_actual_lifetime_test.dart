import 'dart:async';
import 'package:safetyreport/community/cloud_availability.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/community/v3/normal_writer.dart';
import 'package:crypto/crypto.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/upload.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import 'upload_test.dart' as wire;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/ownership/send_coordinator.dart';
import 'package:safetyreport/community/v3/client.dart';
import '../auth/auth_fence_fixture.dart';

class _HeldBody extends http.BaseClient {
  final body = StreamController<List<int>>();
  final started = Completer<void>();
  int calls = 0, aborts = 0;
  AuthExecutionContext? execution;
  int Function()? registeredSlots;
  int slotsAtStart = 0;
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    calls++;
    expect(OwnershipEgress.debugActivePermit, isNotNull);
    execution = AuthExecutionContext.current;
    slotsAtStart = registeredSlots?.call() ?? 0;
    if (request is http.AbortableRequest) {
      request.abortTrigger?.then((_) {
        aborts++;
      });
    }
    started.complete();
    return Future.value(http.StreamedResponse(body.stream, 200));
  }
}

class _HeldHeaders extends http.BaseClient {
  final headers = Completer<http.StreamedResponse>();
  final started = Completer<void>();
  int aborts = 0;
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    if (request is http.AbortableRequest) {
      request.abortTrigger?.then((_) {
        aborts++;
      });
    }
    started.complete();
    return headers.future;
  }
}

class _Units implements AuthBusinessUnitProvider {
  _Units(this.port);
  final WritePort port;
  final ended = Completer<void>();
  final children = <Future<Object?>>[];
  @override
  Future<T> withUnit<T>(
    String dbUuid,
    Future<T> Function(AuthExecutionContext) body,
  ) async {
    try {
      return await AuthExecutionContext.run(
        port,
        body,
        actualChildren: children,
      );
    } finally {
      ended.complete();
    }
  }
}

class _Drain extends ProtectionPort {
  _Drain(this.ended);
  final Future<void> ended;
  final waiting = Completer<void>();
  @override
  Future<AuthProtectedGrant> enterProtection(
    String dbUuid,
    AuthProtectionKind kind,
    String requestId,
  ) async {
    waiting.complete();
    await ended;
    return super.enterProtection(dbUuid, kind, requestId);
  }
}

class _DeferredAck extends http.BaseClient {
  final server = wire.Api();
  final body = StreamController<List<int>>();
  final started = Completer<void>();
  late Map<String, Object?> ack, original;
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    expect(OwnershipEgress.debugActivePermit, isNotNull);
    expect(AuthExecutionContext.current, isNotNull);
    expect(SyncOperationAdmission.ownsCurrentSync, isFalse);
    original =
        (jsonDecode(
                  utf8.decode(gzip.decode(await request.finalize().toBytes())),
                )
                as Map)
            .cast<String, Object?>();
    ack = await server.post('community-ingest-v3', original, compressed: true);
    started.complete();
    return http.StreamedResponse(body.stream, 200);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  V3Http transport(http.Client sink) => V3Http(
    origin: 'https://example.invalid',
    publicKey: 'synthetic',
    client: sink,
    token: ({rejected}) async => 'synthetic',
    current: () async => true,
    responseTimeout: const Duration(milliseconds: 20),
  );

  test(
    'caller body timeout cannot finish the original unit before actual body EOF',
    () async {
      final sink = _HeldBody();
      final children = <Future<Object?>>[];
      sink.registeredSlots = () => children.length;
      final callerTimedOut = Completer<void>();
      var ownerEnded = false;
      final port = WritePort();
      final owner =
          AuthExecutionContext.run(port, (execution) async {
            await expectLater(
              transport(sink).post('community-account/status', {'protocol': 1}),
              throwsA(isA<TimeoutException>()),
            );
            callerTimedOut.complete();
            return 'caller-finished';
          }, actualChildren: children).then((value) {
            ownerEnded = true;
            return value;
          });
      await sink.started.future;
      expect(sink.execution, isNotNull);
      expect(
        sink.slotsAtStart,
        1,
        reason: 'slot must exist before the raw sink starts',
      );
      await callerTimedOut.future;
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(sink.aborts, 1);
      expect(
        ownerEnded,
        isFalse,
        reason: 'an ignored abort is not actual completion',
      );
      // The fake sink deliberately ignores abort until EOF. There is no invented
      // force-End deadline; release it explicitly so this test leaves no child.
      sink.body.add(utf8.encode('{}'));
      await sink.body.close();
      expect(await owner, 'caller-finished');
      expect(ownerEnded, isTrue);
      expect(sink.calls, 1);
      expect(
        port.begin,
        0,
        reason: 'lifetime registration grants no SQL permission',
      );
    },
  );
  test(
    'late header error after timeout settles the slot without unhandled errors',
    () async {
      final sink = _HeldHeaders();
      final callerTimedOut = Completer<void>();
      var ownerEnded = false;
      final owner = AuthExecutionContext.run(WritePort(), (_) async {
        await expectLater(
          transport(sink).post('community-account/status', {'protocol': 1}),
          throwsA(isA<TimeoutException>()),
        );
        callerTimedOut.complete();
      }).whenComplete(() => ownerEnded = true);
      await sink.started.future;
      await callerTimedOut.future;
      expect(ownerEnded, isFalse);
      expect(sink.aborts, 1);
      sink.headers.completeError(StateError('late_transport_error'));
      await owner;
      expect(ownerEnded, isTrue);
    },
  );
  test(
    'current-null legal request creates no native execution or fake ticket',
    () async {
      final sink = _HeldBody();
      expect(AuthExecutionContext.current, isNull);
      final request = transport(
        sink,
      ).post('community-account/status', {'protocol': 1});
      await sink.started.future;
      expect(sink.execution, isNull);
      sink.body.add(utf8.encode('{}'));
      await sink.body.close();
      expect(await request, isEmpty);
      expect(sink.calls, 1);
    },
  );
  test(
    'normal Cloud observation never substitutes its timeout for actual body EOF or native End',
    () async {
      const owner = '33333333-3333-4333-8333-333333333333';
      final f = FenceFixture();
      await f.open(seed: false);
      addTearDown(f.close);
      await f.seedAuthority(owner: owner, login: 'login-1');
      f.session = const ExternalAuthSession(
        ownerId: owner,
        loginInstance: 'login-1',
        usable: true,
      );
      await f.store.setMeta('local_dataset_id', 'local');
      await f.store.setContext({
        'dataset_key': 'a' * 64,
        'contributor_fingerprint': sha256
            .convert(utf8.encode('sr-community-account|v1|$owner'))
            .toString()
            .substring(0, 32),
        'connection_id': '55555555-5555-4555-8555-555555555555',
        'consent_grant_id': '66666666-6666-4666-8666-666666666666',
        'writer_epoch': 7,
      });
      SharedPreferences.setMockInitialValues({'sharing_selected_v1': true});
      FlutterSecureStorage.setMockInitialValues({});
      final cloud = CloudAvailability(f.store, 'https://example.invalid');
      CloudAvailability.shared = cloud;
      addTearDown(() {
        CloudAvailability.shared = null;
        cloud.dispose();
      });
      final units = _Units(f.native);
      AuthCommitFenceBindings.businessUnits = units;
      addTearDown(() => AuthCommitFenceBindings.businessUnits = null);
      final sink = _DeferredAck();
      final actualApi = V3Http(
        origin: 'https://example.invalid',
        publicKey: 'synthetic',
        client: sink,
        token: ({rejected}) async => 'synthetic',
        current: () async => true,
        responseTimeout: const Duration(milliseconds: 20),
      );
      final callerTimedOut = Completer<void>();
      var ended = false;
      final run = NormalV3Writer.run(
        store: f.store,
        sharing: SharingStatusService(
          serverCheck: () async => SharingServerDecision.allowed,
        ),
        owner: owner,
        readSession: f.readSession,
        body: (writer) =>
            CloudAvailability.withWriteExecutor(writer.atomic, () async {
              final state = writer.state('cloud-held');
              await state.initialize();
              await expectLater(
                V3Upload(
                  api: actualApi,
                  state: state,
                  session: () async => wire.issued(),
                  sequence: (_) async => 1,
                  sign: (_) async =>
                      Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
                  current: () async => true,
                  runId: () async => 'original',
                ).run(
                  inputs: [wire.input('held')],
                  version: '2.7.6',
                  trigger: 'realtime',
                  datasetKey: 'a' * 64,
                ),
                throwsA(isA<TimeoutException>()),
              );
              callerTimedOut.complete();
              return 'caller-finished';
            }),
      ).whenComplete(() => ended = true);
      await sink.started.future;
      await callerTimedOut.future;
      expect(ended, false);
      expect(units.ended.isCompleted, false);
      expect(await f.store.leaseRow('personal_sync'), isNull);
      sink.body.add(utf8.encode(jsonEncode(sink.ack)));
      await sink.body.close();
      expect(await run, 'caller-finished');
      expect(ended, true);
      expect(units.ended.isCompleted, true);
      final saved = SqlV3State.readOnly(f.store.db, 'cloud-held');
      final id = ((sink.original['events'] as List).single as Map)['event_id'];
      expect(await saved.read('batch:$id'), sink.original);
      expect(await saved.read('ack:$id'), isNull);
      expect(sink.server.sent.length, 1);
    },
  );

  test(
    'account change joins real HTTP then rejects late ACK SQL and preserves original batch',
    () async {
      const owner = '33333333-3333-4333-8333-333333333333';
      final fixture = FenceFixture();
      await fixture.open(seed: false);
      addTearDown(fixture.close);
      await fixture.seedAuthority(owner: owner, login: 'login-1');
      fixture.session = const ExternalAuthSession(
        ownerId: owner,
        loginInstance: 'login-1',
        usable: true,
      );
      await fixture.store.setMeta('local_dataset_id', 'local');
      await fixture.store.setContext({
        'dataset_key': 'a' * 64,
        'contributor_fingerprint': sha256
            .convert(utf8.encode('sr-community-account|v1|$owner'))
            .toString()
            .substring(0, 32),
        'connection_id': '55555555-5555-4555-8555-555555555555',
        'consent_grant_id': '66666666-6666-4666-8666-666666666666',
        'writer_epoch': 7,
      });
      SharedPreferences.setMockInitialValues({'sharing_selected_v1': true});
      FlutterSecureStorage.setMockInitialValues({});
      final sharing = SharingStatusService(
        serverCheck: () async => SharingServerDecision.allowed,
      );
      final units = _Units(fixture.native);
      AuthCommitFenceBindings.businessUnits = units;
      addTearDown(() => AuthCommitFenceBindings.businessUnits = null);
      final sink = _DeferredAck();
      final api = V3Http(
        origin: 'https://example.invalid',
        publicKey: 'synthetic',
        client: sink,
        token: ({rejected}) async => 'synthetic',
        current: () async => true,
        responseTimeout: const Duration(seconds: 5),
      );
      final upload = NormalV3Writer.run(
        store: fixture.store,
        sharing: sharing,
        owner: owner,
        readSession: fixture.readSession,
        body: (writer) async {
          final state = writer.state('scope');
          await state.initialize();
          return V3Upload(
            api: api,
            state: state,
            session: () async => wire.issued(),
            sequence: (_) async => 1,
            sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
            current: () async => true,
            runId: () async => '11111111-1111-4111-8111-111111111111',
          ).run(
            inputs: [wire.input('source')],
            version: '2.7.5',
            trigger: 'realtime',
            datasetKey: 'a' * 64,
          );
        },
      );
      final denied = expectLater(
        upload,
        throwsA(
          isA<V3Failure>().having(
            (error) => error.code,
            'reason',
            isIn(['normal_admission_busy', 'storage_wait']),
          ),
        ),
      );
      await sink.started.future;
      expect(await fixture.store.leaseRow('personal_sync'), isNull);
      expect(fixture.native.open, 0);
      expect(units.children, hasLength(1));
      final state = SqlV3State.readOnly(fixture.store.db, 'scope');
      final event =
          ((sink.original['events'] as List).single as Map)['event_id']
              as String;
      expect(await state.read('batch:$event'), sink.original);
      final drain = _Drain(units.ended.future);
      fixture.controller = AuthTransitionController(
        fence: fixture.fence,
        protection: drain,
      );
      final request = await fixture.controller.prepare(
        AuthTransitionTarget.login('other-owner', 'other-login'),
      );
      final changed =
          SyncOperationAdmission.runAccountChange<AuthTransitionResult?>(
            (guard) => fixture.controller.runWithAccountChangeGuard(
              guard,
              request,
              effect: (_) async {
                fixture.session = const ExternalAuthSession(
                  ownerId: 'other-owner',
                  loginInstance: 'other-login',
                  usable: true,
                );
              },
              readSession: fixture.readSession,
            ),
            null,
            refreshScope: () async {},
            checkMemory: () {},
            openStore: () async => fixture.store,
          );
      await drain.waiting.future;
      expect(
        units.ended.isCompleted,
        isFalse,
        reason: 'native drain must still wait for actual body',
      );
      sink.body.add(utf8.encode(jsonEncode(sink.ack)));
      await sink.body.close();
      await denied;
      expect(await changed, isNotNull);
      expect(await state.read('ack:$event'), isNull);
      expect(await state.read('batch:$event'), sink.original);
      expect(sink.server.sent, hasLength(1));
    },
  );
}
