// Upload fence counterexample matrix (written before the upload cost fix, D310).
// Each cell must pass on the unfixed code 3e5bdd9e and after every fix step.
import 'dart:async';
import 'package:safetyreport/community/cloud_availability.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:community_attestation/community_attestation.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/v3/app_runtime.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/ownership/applied_view.dart'
    show OwnershipUnknown;
import 'package:safetyreport/services/sync_operation_admission.dart';
import 'normal_source_fixture.dart';
import 'package:safetyreport/community/ownership/admission.dart' show ownershipUploadKey;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' show ConflictAlgorithm;
import '../ownership/support_summary_test.dart' show blocked;
import 'upload_test.dart' as wire;
import '../auth/auth_fence_fixture.dart';
import '../fake_account.dart';
import '../ownership/common_status_test.dart' as ownership;
import '../../support/capture_judge.dart';

class _Auth extends StubAuthService {
  @override
  Future<({String owner, String loginEpoch})?> workLogIdentity() async =>
      (owner: NormalSourceFixture.owner, loginEpoch: 'work-log-scope');
  static const original = ExternalAuthSession(
    ownerId: NormalSourceFixture.owner,
    loginInstance: 'original-login-instance',
    usable: true,
  );
  ExternalAuthSession session = original;
  @override
  Future<ExternalAuthSession?> externalAuthSession() async => session;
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


/// Ordered events: native permits, token callbacks, actual requests.
final events = <String>[];
Future<void> Function()? onToken;
void Function(String route)? onRoute;

class _RecordingPort extends WritePort {
  @override
  Future<AuthPermitReservation> beginWrite() async {
    final r = await super.beginWrite();
    events.add(r.granted ? 'grant' : 'deny');
    return r;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late NormalSourceFixture f;
  late _Auth auth;
  late _Units units;
  late V3Http api;
  late http.Client client;
  int sequence = 0;
  final routes = <String>[];
  String? lock;
  String? expectedCollector;
  Completer<void>? holdRaw;
  late Completer<void> rawStarted;
  setUp(() async {
    f = NormalSourceFixture();
    await f.open();
    auth = _Auth();
    units = _Units(_RecordingPort());
    events.clear();
    onToken = null;
    onRoute = null;
    sequence = 0;
    routes.clear();
    lock = null;
    expectedCollector = null;
    holdRaw = null;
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
          expect(AuthExecutionContext.current, isNotNull);
          expect(units.port.open, 0);
          if (call.method == 'nextSequence') return ++sequence;
          if (call.method == 'sign') {
            return Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]);
          }
          throw MissingPluginException();
        });
    client = MockClient((request) async {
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
      expect(
        AuthCommitFence.debugOpenReads,
        0,
        reason: 'I3: no fence read transaction is open during HTTP',
      );
      final route = request.url.path.split('/functions/v1/').last;
      routes.add(route);
      events.add('request:$route');
      onRoute?.call(route);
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
      if (route == 'community-account/status') {
        response = {'account_upload': ownership.allowedCtl('8')};
      } else if (route == 'community-ingest-v3/ownership-status') {
        response = ownership.page();
      } else {
        response = await f.server.post(
          route,
          body,
          compressed: route == 'community-ingest-v3',
        );
      }
      if (route == 'community-ingest-v3' && holdRaw != null) {
        if (!rawStarted.isCompleted) rawStarted.complete();
        await holdRaw!.future;
      }
      return http.Response(jsonEncode(response), 200);
    });
    api = V3Http(
      origin: 'https://example.supabase.co',
      publicKey: 'synthetic',
      client: client,
      token: ({rejected}) async {
        events.add('token');
        await onToken?.call();
        return 'synthetic';
      },
      current: () async => true,
      sendGate: () async => true,
    );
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
  }) => V3AppRuntime.forTesting(
    auth: auth,
    identity: (owner: NormalSourceFixture.owner, loginEpoch: 'work-log-scope'),
    client: client,
    api: api,
    store: f.store,
    sharing: inject ? f.sharing : null,
    participation: participation,
    testUploadSession: () async {
      expect(AuthExecutionContext.current, isNotNull);
      return wire.issued();
    },
  );
  Future<Map<String, int>> upload(V3AppRuntime value) => value.upload(
    f.context,
    '2.7.5',
    'realtime',
    ownsLease: () async =>
        throw StateError('raw external lease writer forbidden'),
    leaseOwner: 'synthetic-lease',
  );

  // ---- Counterexample matrix (written BEFORE the cost fix; must pass on the
  // unfixed code and after every step). ----
  String label(Object e) => switch (e) {
    V3Failure f => 'V3Failure:${f.code}',
    AuthFenceWait w => '${w.runtimeType}:${w.code}',
    SyncAdmissionDenied d => 'SyncAdmissionDenied:${d.reason.name}',
    StateError s => 'StateError:${s.message}',
    _ => e.runtimeType.toString(),
  };
  int ingestRequests() =>
      routes.where((r) => r == 'community-ingest-v3').length;
  Future<List<String>> batchKeys() async =>
      (await f.state.entries('batch:')).keys.toList();
  const far = '2099-01-01T00:00:00.000Z';
  final cuts = <String, Future<void> Function()>{
    'auth-generation': () => f.store.db.update('auth_authority', {
      'auth_generation': 2,
    }, where: 'id=1'),
    'work-generation': () => f.store.setMeta('work_generation', '1'),
    'access-denial': () async {
      await f.store.setMeta('access_explicit_denial_v1', 'consent_revoked');
      await f.store.setMeta('access_denial_revision_v1', '1');
    },
    'binding': () => f.store.setContext({
      ...f.context,
      'connection_id': '77777777-7777-4777-8777-777777777777',
      'writer_epoch': 8,
    }),
    'db-incarnation': () => f.store.setMeta('db_incarnation', 'db-2'),
    'ownership-hold': () => f.store.setMeta(
      ownershipUploadKey('db-1', NormalSourceFixture.owner),
      jsonEncode(blocked()),
    ),
    'sharing-off': () async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('sharing_selected_v1', false);
    },
    'upload-lease-lost': () => f.store.db.update('leases', {
      'owner': 'another-run',
      'until': far,
    }, where: "name='upload'"),
  };
  // Another engine's collector holds personal_sync (independent upload must yield).
  Future<void> collectorStarts() => f.store.db.insert('leases', {
    'name': 'personal_sync',
    'owner': 'background-collector',
    'until': far,
  }, conflictAlgorithm: ConflictAlgorithm.replace);

  Future<String> independent() => upload(
    runtime(),
  ).then((v) => 'ok:sent=${v['sent']}', onError: (Object e) => label(e));
  Future<String> participating(
    Future<String> Function(SyncSqlParticipation permit) body,
  ) async {
    String? out;
    await SyncOperationAdmission.runPersonal(
      () => SyncEngine.withCollectionUploadPump(
        sharing: personalOnlyInTest,
        () async {
          expectedCollector =
              (await f.store.leaseRow('personal_sync'))!['owner'] as String;
          out = await body(SyncOperationAdmission.issueSqlParticipation()!);
        },
      ),
      null,
      openStore: () async => f.store,
    );
    expectedCollector = null;
    return out!;
  }

  Future<String> asParticipant(SyncSqlParticipation permit) =>
      SyncOperationAdmission.runDetached(
        () => upload(runtime(participation: permit)),
      ).then((v) => 'ok:sent=${v['sent']}', onError: (Object e) => label(e));

  Future<String?> firstEventId() async {
    final rows = await f.store.db.query(
      'source_journal',
      columns: ['event_id'],
      where: 'source_report_id=?',
      whereArgs: [f.id(1)],
    );
    return rows.isEmpty ? null : rows.first['event_id'] as String?;
  }

  Future<void> seedTwo() async {
    await f.seed(2);
    await f.observe(1, 'first-body');
    await f.observe(2, 'second-body');
  }

  // Values observed on the unfixed code (3e5bdd9e). The cost fix must keep them (I7).
  const t1 = <String, Map<String, String>>{
    'independent': {
      'auth-generation': 'AuthFenceWait:original_operation_changed',
      'work-generation': 'AuthFenceWait:work_generation_changed',
      'access-denial': 'AuthFenceWait:access_denial_changed',
      'binding': 'AuthFenceWait:original_operation_changed',
      'db-incarnation': 'AuthDbObservedMismatch:db_replaced',
      'ownership-hold': 'SyncAdmissionDenied:ownershipBlocked',
      'sharing-off': 'V3Failure:sharing_not_allowed',
      'upload-lease-lost': 'V3Failure:context_mismatch',
      // busy (V3Failure normal_admission_busy, retryable) becomes storage_wait
      // because V3Upload.run then records 'retry' and that write is refused by
      // the same collector lease; its catch maps it (upload.dart:711-728).
      'collector-running': 'V3Failure:storage_wait',
    },
    'participating': {
      'auth-generation': 'AuthFenceWait:original_operation_changed',
      'work-generation': 'AuthFenceWait:work_generation_changed',
      'access-denial': 'AuthFenceWait:access_denial_changed',
      'binding': 'AuthFenceWait:original_operation_changed',
      'db-incarnation': 'AuthDbObservedMismatch:db_replaced',
      'ownership-hold': 'SyncAdmissionDenied:ownershipBlocked',
      'sharing-off': 'V3Failure:sharing_not_allowed',
      'upload-lease-lost': 'V3Failure:context_mismatch',
    },
  };
  const t2 = <String, Map<String, String>>{
    'independent': {
      'auth-generation': 'AuthFenceWait:original_operation_changed',
      'work-generation': 'AuthFenceWait:work_generation_changed',
      'access-denial': 'AuthFenceWait:access_denial_changed',
      'binding': 'AuthFenceWait:original_operation_changed',
      'db-incarnation': 'AuthDbObservedMismatch:db_replaced',
      'ownership-hold': 'SyncAdmissionDenied:ownershipBlocked',
      'sharing-off': 'V3Failure:sharing_not_allowed',
      'upload-lease-lost': 'V3Failure:context_mismatch',
      // same mapping as collector-running (upload.dart:711-728)
      'collector-starts': 'V3Failure:storage_wait',
    },
    'participating': {
      'auth-generation': 'AuthFenceWait:original_operation_changed',
      'work-generation': 'AuthFenceWait:work_generation_changed',
      'access-denial': 'AuthFenceWait:access_denial_changed',
      'binding': 'AuthFenceWait:original_operation_changed',
      'db-incarnation': 'AuthDbObservedMismatch:db_replaced',
      'ownership-hold': 'SyncAdmissionDenied:ownershipBlocked',
      'sharing-off': 'V3Failure:sharing_not_allowed',
      'upload-lease-lost': 'V3Failure:context_mismatch',
    },
  };

  for (final mode in ['independent', 'participating']) {
    for (final cut in [...cuts.keys, if (mode == 'independent') 'collector-running']) {
      test('T1 $mode: $cut after the run captured its operation, before its first request leaves: zero requests', () async {
        await seedTwo();
        var cutDone = false;
        onToken = () async {
          if (cutDone) return;
          cutDone = true;
          if (cut == 'collector-running') {
            await collectorStarts();
          } else {
            await cuts[cut]!();
          }
        };
        final outcome = mode == 'independent'
            ? await independent()
            : await participating(asParticipant);
        expect(cutDone, isTrue);
        // upload-lease-lost was ['community-ingest-v3/ownership-status'] before the
        // fix after S2′: the gate folded "not the lease owner" into
        // OwnershipUnknown and the ownership read still left. A run that lost the
        // upload lease now sends nothing (send window throws context_mismatch).
        expect(routes, isEmpty, reason: 'no server request after the cut');
        expect(f.server.sent, isEmpty);
        final first = await firstEventId();
        expect(
          (await batchKeys()).where((k) => k != 'batch:$first'),
          isEmpty,
          reason: 'no work for the next report',
        );
        expect(units.port.open, 0);
        final pinned = t1[mode]![cut];
        if (pinned != null) expect(outcome, pinned);
      });
    }
    for (final cut in [
      ...cuts.keys,
      if (mode == 'independent') 'collector-starts',
    ]) {
      test('T2 $mode: $cut during the first raw request: no new request, no late ACK', () async {
        await seedTwo();
        holdRaw = Completer<void>();
        Future<String> run(Future<String> Function() start) async {
          final started = start();
          await rawStarted.future;
          if (cut == 'collector-starts') {
            await collectorStarts();
          } else {
            await cuts[cut]!();
          }
          holdRaw!.complete();
          return started;
        }
        final outcome = mode == 'independent'
            ? await run(independent)
            : await participating((permit) => run(() => asParticipant(permit)));
        expect(outcome, t2[mode]![cut]);
        expect(ingestRequests(), 1, reason: 'no new request after the cut');
        expect(f.server.sent, hasLength(1));
        final id = ((f.server.sent.single['events'] as List).single as Map)['event_id'];
        expect((await batchKeys()), ['batch:$id'], reason: 'no batch for the next report');
        // I5 included: after the upload lease is lost the in-flight ACK is not
        // recorded either (its write follows a fence(), upload.dart:1684).
        expect(await f.state.read('ack:$id'), isNull, reason: 'late ACK refused');
        expect(await f.state.read('tracking:$id'), isNull);
        expect(await f.state.entries('settlement:'), isEmpty);
        expect(units.port.open, 0);
      });
    }
    test('every request in a normal $mode upload follows a granted native write after its token', () async {
      await seedTwo();
      final outcome = mode == 'independent'
          ? await independent()
          : await participating(asParticipant);
      expect(outcome, 'ok:sent=2');
      final requests = [
        for (var i = 0; i < events.length; i++)
          if (events[i].startsWith('request:')) i,
      ];
      expect(requests, isNotEmpty);
      for (final r in requests) {
        final token = events.lastIndexOf('token', r);
        expect(token, greaterThanOrEqualTo(0), reason: events[r]);
        expect(
          events.sublist(token, r),
          contains('grant'),
          reason: '${events[r]}: a native write permit between its token and the send',
        );
      }
    });
    test('native stop after the last SQL write of the ingest request ($mode): zero ingest requests', () async {
      await seedTwo();
      var armed = false, stopped = false;
      onRoute = (route) {
        if (route == 'community-account/status') armed = true;
      };
      onToken = () async {
        if (armed && !stopped) {
          // The ledger revokes the unit; a stop is never undone (CampaignLedger acquireStop).
          units.port.stop = true;
          stopped = true;
        }
      };
      final outcome = mode == 'independent'
          ? await independent()
          : await participating(asParticipant);
      expect(stopped, isTrue, reason: 'the stop was armed inside the ingest preparation');
      expect(ingestRequests(), 0);
      expect(f.server.sent, isEmpty);
      expect(outcome, startsWith('AuthFenceWait'));
    });
    // Single-layer cells (UPLOAD-COST-FIX-2, review recommendation 1). Each
    // check of the send path must refuse ON ITS OWN: the later layers re-check
    // the same facts (every fenced write renews the lease, the send renews it
    // and re-verifies), so the run-level cells above stay the same when one
    // layer is gone. Each probe changes one fact inside the first token
    // callback of a normal upload, calls that one check of the runtime's real
    // gate, records its value and the native write permits it took, and puts
    // the fact back; the upload must then finish normally.
    test('each send-path check refuses on its own ($mode)', () async {
      await seedTwo();
      final probes = <String, Object?>{};
      var probed = false;
      int grants() => events.where((e) => e == 'grant').length;
      onToken = () async {
        final gate = api.ownershipGate;
        if (probed || gate == null) return;
        probed = true;
        final lease = (await f.store.leaseRow('upload'))!;
        expect(lease['owner'], 'synthetic-lease');
        // A lease far from expiry, so no probe renews it on the way.
        Future<void> baseLease() => f.store.db.update('leases', {
          'owner': 'synthetic-lease',
          'until': far,
        }, where: "name='upload'");
        Future<void> steal() => f.store.db.update('leases', {
          'owner': 'another-run',
        }, where: "name='upload'");
        Future<void> probe(
          String name,
          Future<void> Function() cut,
          Future<Object?> Function() call,
          Future<void> Function() restore,
        ) async {
          await baseLease();
          await cut();
          final before = grants();
          final value = await call().then(
            (v) => v is OwnershipUnknown ? 'OwnershipUnknown:${v.reason}' : v,
            onError: (Object e) => label(e),
          );
          probes[name] = {'value': value, 'grants': grants() - before};
          await restore();
        }

        // I: another run owns the upload lease (not expired).
        await probe('lease-owner', steal, gate.current, baseLease);
        await probe('lease-owner-send', steal, gate.currentForSend!, baseLease);
        // L: this run's lease has expired (owner unchanged).
        await probe(
          'lease-expired',
          () => f.store.db.update('leases', {
            'until': '2000-01-01T00:00:00.000Z',
          }, where: "name='upload'"),
          gate.current,
          baseLease,
        );
        // K: the send window's renewal finds 0 rows.
        await probe(
          'send-renewal-0-rows',
          steal,
          () => gate.sql<bool>((tx) => gate.renewInTx!(tx)),
          baseLease,
        );
        // H: the session identity changed after the run captured its ticket
        // (the auth rows and the work-log identity did not).
        await probe(
          'session-identity',
          () async => auth.session = const ExternalAuthSession(
            ownerId: NormalSourceFixture.owner,
            loginInstance: 'another-login-instance',
            usable: true,
          ),
          gate.sendReadiness,
          () async => auth.session = _Auth.original,
        );
        // J (independent only): another engine's collector holds personal_sync.
        if (mode == 'independent') {
          final collector = await f.store.leaseRow('personal_sync');
          expect(collector, isNull);
          await probe(
            'collector-running',
            collectorStarts,
            gate.current,
            () => f.store.db.delete('leases', where: "name='personal_sync'"),
          );
        }
        await f.store.db.update('leases', {
          'owner': lease['owner'],
          'until': lease['until'],
        }, where: "name='upload'");
      };
      final outcome = mode == 'independent'
          ? await independent()
          : await participating(asParticipant);
      expect(probed, isTrue);
      expect(probes, {
        'lease-owner': {'value': false, 'grants': 0},
        'lease-owner-send': {
          'value': 'V3Failure:context_mismatch',
          'grants': 0,
        },
        'lease-expired': {'value': false, 'grants': 0},
        'send-renewal-0-rows': {
          'value': 'V3Failure:context_mismatch',
          'grants': 1,
        },
        'session-identity': {'value': 'OwnershipUnknown:identity', 'grants': 0},
        if (mode == 'independent')
          'collector-running': {
            'value': 'V3Failure:normal_admission_busy',
            'grants': 0,
          },
      });
      expect(outcome, 'ok:sent=2', reason: 'every probe put its fact back');
    });
  }
}
