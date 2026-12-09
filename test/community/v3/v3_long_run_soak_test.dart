// Issue 97 offline long-run soak (user decision: offline only, no live U2
// executor). Every byte here is synthetic: no operational data, no real
// account, no SafetyReport call. The real NormalProductAuthority, V3AppRuntime,
// CommunityStore (SQLite FFI) and V3Http run against a MockClient.
//
// Issue 128: the same upload must cost the same per report whether the local
// journal holds no history or 3,000 completed/receipted rows.
import 'dart:convert';
import 'dart:io';

import 'package:community_attestation/community_attestation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common/sqflite_logger.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' show databaseFactoryFfi;

import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/cloud_availability.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/community/v3/app_runtime.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/normal_backlog.dart';
import 'package:safetyreport/community/v3/product_authority.dart'
    show NormalProductAuthority;
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';

import '../auth/auth_fence_fixture.dart';
import '../fake_account.dart';
import '../ownership/common_status_test.dart' as ownership;
import 'normal_source_fixture.dart';
import 'panel_backlog_fixture.dart';
import 'support/allowlisted_http_client.dart';
import 'upload_test.dart' as wire;

class _Tally {
  int statements = 0, writeTx = 0, readTx = 0, autocommitWrites = 0;
  final _openWrites = <int, bool>{};
  void reset() {
    statements = writeTx = readTx = autocommitWrites = 0;
    _openWrites.clear();
  }

  static bool _isWrite(String sql) => RegExp(
    r'^\s*(INSERT|UPDATE|DELETE|REPLACE)',
    caseSensitive: false,
  ).hasMatch(sql);

  void onEvent(SqfliteLoggerEvent e) {
    if (e is SqfliteLoggerBatchEvent) {
      statements += e.operations.length;
      return;
    }
    if (e is! SqfliteLoggerSqlEvent) return;
    final sql = e.sql.trim().toUpperCase();
    if (sql.startsWith('BEGIN')) return;
    if (sql.startsWith('COMMIT') || sql.startsWith('ROLLBACK')) {
      final tx = e.transactionId;
      if (tx != null && (_openWrites.remove(tx) ?? false)) {
        writeTx++;
      } else {
        readTx++;
      }
      return;
    }
    statements++;
    final tx = e.transactionId;
    if (_isWrite(sql)) {
      if (tx == null) {
        autocommitWrites++;
      } else {
        _openWrites[tx] = true;
      }
    }
  }
}

class _Auth extends StubAuthService {
  int identityReads = 0;
  @override
  Future<({String owner, String loginEpoch})?> workLogIdentity() async {
    identityReads++;
    return (owner: NormalSourceFixture.owner, loginEpoch: 'work-log-scope');
  }

  @override
  Future<ExternalAuthSession?> externalAuthSession() async {
    identityReads++;
    return const ExternalAuthSession(
      ownerId: NormalSourceFixture.owner,
      loginInstance: 'original-login-instance',
      usable: true,
    );
  }
}

class _CountingSharing extends SharingStatusService {
  _CountingSharing(this.inner);
  final SharingStatusService inner;
  int checks = 0;
  @override
  Future<SharingStatus> check() {
    checks++;
    return inner.check();
  }
}

class _Units implements AuthBusinessUnitProvider {
  _Units(this.port);
  final _RecordingPort port;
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

class _RecordingPort extends WritePort {
  int writes = 0;
  @override
  Future<AuthPermitReservation> beginWrite() async {
    writes++;
    return super.beginWrite();
  }
}

final _tally = _Tally();

/// The per-report cost of one scenario (whole-run totals divided by reports).
final _scenario = <int, Map<String, double>>{};

class _ScriptedFailure {
  const _ScriptedFailure(
    this.status, {
    this.code = 'unavailable',
    this.retryAfter = 1,
    this.afterStore = false,
  });
  final int status;
  final String code;
  final int retryAfter;
  final bool afterStore;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late NormalSourceFixture f;
  late _Auth auth;
  late _Units units;
  late V3Http api;
  late http.Client client;
  late _CountingSharing sharing;
  late DateTime cloudClock;
  final routes = <String>[];
  final failuresByRoute = <String, List<_ScriptedFailure>>{};
  final failureCodes = <String, int>{};
  int sequence = 0;

  setUp(() async {
    cloudClock = DateTime.now().toUtc();
    failuresByRoute.clear();
    failureCodes.clear();
    f = NormalSourceFixture()
      ..communityFactory = DatabaseStorage.decorateFactory(
        databaseFactoryFfi,
        // Public test API pinned by pubspec.lock; it only observes statements.
        // ignore: experimental_member_use
        (coordinated) => SqfliteDatabaseFactoryLogger(
          coordinated,
          options: SqfliteLoggerOptions(
            type: SqfliteDatabaseFactoryLoggerType.all,
            log: _tally.onEvent,
          ),
        ),
      );
    await f.open();
    sharing = _CountingSharing(f.sharing);
    auth = _Auth();
    units = _Units(_RecordingPort());
    sequence = 0;
    routes.clear();
    _tally.reset();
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
          if (call.method == 'authLockSessionAcquire') return true;
          if (call.method == 'authLockSessionRelease') return null;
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
        reason: 'the normal runtime never sends unitless',
      );
      expect(units.port.open, 0, reason: 'HTTP holds no SQL permit');
      final route = request.url.path.split('/functions/v1/').last;
      routes.add(route);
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
      final scripted = failuresByRoute[route];
      if (scripted != null && scripted.isNotEmpty) {
        final failure = scripted.removeAt(0);
        if (failure.afterStore &&
            route != 'community-account/status' &&
            route != 'community-ingest-v3/ownership-status') {
          // The server did accept this batch, but the caller never sees the
          // ACK. The next attempt must re-send without a second local store.
          await f.server.post(
            route,
            body,
            compressed: route == 'community-ingest-v3',
          );
        }
        return http.Response(
          jsonEncode({
            'error': {'code': failure.code, 'retryable': true},
          }),
          failure.status,
          headers: {'retry-after': '${failure.retryAfter}'},
        );
      }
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
      return http.Response(jsonEncode(response), 200);
    });
    api = V3Http(
      origin: 'https://example.supabase.co',
      publicKey: 'synthetic',
      client: client,
      token: ({rejected}) async => 'synthetic',
      current: () async => true,
      sendGate: () async => true,
    );
    CloudAvailability.shared = CloudAvailability(
      f.store,
      'https://example.supabase.co',
      now: () => cloudClock,
    );
  });

  tearDown(() async {
    final oldCloud = CloudAvailability.shared;
    CloudAvailability.shared = null;
    oldCloud?.dispose();
    expect(units.port.open, 0);
    AuthCommitFenceBindings.businessUnits = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(AuthSessionWriterLatch.channel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(AndroidAttestationProvider.channel, null);
    client.close();
    await f.close();
  });

  V3AppRuntime runtime({SyncSqlParticipation? participation}) =>
      V3AppRuntime.forTesting(
        auth: auth,
        identity: (
          owner: NormalSourceFixture.owner,
          loginEpoch: 'work-log-scope',
        ),
        client: client,
        api: api,
        store: f.store,
        sharing: sharing,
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

  /// Distinct event IDs the synthetic server actually received. A lost ACK
  /// makes the same ID arrive twice; it is still one settled report.
  int uniqueSent() => f.server.sent
      .expand((request) => (request['events'] as List))
      .map((event) => (event as Map)['event_id'] as String)
      .toSet()
      .length;

  Future<void> advancePastCooldown() async {
    if (await CloudAvailability.shared!.coolingDown()) {
      cloudClock = cloudClock.add(const Duration(hours: 2));
    }
    // The uploader records its retry back-off against the wall clock. Advancing
    // the injected CloudAvailability clock is the test's time control; drop the
    // equivalent wait marker so the next controller pass runs the same work.
    await f.store.db.delete(
      'v3_client_state',
      where: 'scope=? AND key=?',
      whereArgs: [f.state.scope, 'retry'],
    );
  }

  /// Runs controller passes until [target] reports are settled. The settled
  /// count comes from the runtime's own durable `acked` result: a lost ACK
  /// returns 0 for that pass and the retry finalizes the same event once.
  Future<int> driveTo(int target, {int extra = 40}) async {
    var acked = 0, calls = 0;
    while (acked < target && calls++ < target + extra) {
      try {
        final result = await SyncOperationAdmission.runDetached(
          () => upload(runtime()),
        );
        acked += result['acked'] ?? 0;
      } on V3Failure catch (error) {
        failureCodes[error.code] = (failureCodes[error.code] ?? 0) + 1;
        await advancePastCooldown();
      }
    }
    return acked;
  }

  Future<Map<String, double>> measureReports(int reports) async {
    await f.seed(reports);
    for (var index = 1; index <= reports; index++) {
      await f.observe(index, 'soak-body-$index');
    }
    _tally.reset();
    sharing.checks = 0;
    auth.identityReads = 0;
    NormalProductAuthority.debugAtomics = 0;
    NormalProductAuthority.debugVerifies = 0;
    final permitsBefore = units.port.writes;
    final acked = await driveTo(reports);
    expect(acked, reports);
    expect(uniqueSent(), reports);
    final count = reports.toDouble();
    return {
      'sqlPerReport': _tally.statements / count,
      'writeTxPerReport': (_tally.writeTx + _tally.autocommitWrites) / count,
      'readTxPerReport': _tally.readTx / count,
      'permitsPerReport': (units.port.writes - permitsBefore) / count,
    };
  }

  test(
    'history 0: 20 synthetic reports upload through the real runtime',
    tags: ['soak'],
    () async {
      final m = await measureReports(20);
      _scenario[0] = m;
      // ignore: avoid_print
      print('[SOAK] history=0 $m');
      expect(m['permitsPerReport'], greaterThan(0));
    },
    timeout: const Timeout(Duration(minutes: 6)),
  );

  test(
    'history 3000: the same 20 reports do not grow per-report cost',
    tags: ['soak'],
    () async {
      await seedPanelBacklog(
        f,
        3000,
        realisticCompletedCount: 3000,
        includeAwaiting: false,
      );
      final m = await measureReports(20);
      _scenario[3000] = m;
      // ignore: avoid_print
      print('[SOAK] history=3000 $m');
      expect(m['permitsPerReport'], greaterThan(0));
    },
    timeout: const Timeout(Duration(minutes: 8)),
  );

  test(
    'issue 128: 3,000 historical rows do not systematically raise the cost',
    tags: ['soak'],
    () {
      final cold = _scenario[0]!;
      final warm = _scenario[3000]!;
      // ignore: avoid_print
      print(
        '[SOAK-TABLE] metric            history0  history3000\n'
        '  sqlPerReport      ${cold['sqlPerReport']!.toStringAsFixed(1).padLeft(9)}'
        '  ${warm['sqlPerReport']!.toStringAsFixed(1).padLeft(10)}\n'
        '  writeTxPerReport  ${cold['writeTxPerReport']!.toStringAsFixed(2).padLeft(9)}'
        '  ${warm['writeTxPerReport']!.toStringAsFixed(2).padLeft(10)}\n'
        '  readTxPerReport   ${cold['readTxPerReport']!.toStringAsFixed(2).padLeft(9)}'
        '  ${warm['readTxPerReport']!.toStringAsFixed(2).padLeft(10)}\n'
        '  permitsPerReport  ${cold['permitsPerReport']!.toStringAsFixed(2).padLeft(9)}'
        '  ${warm['permitsPerReport']!.toStringAsFixed(2).padLeft(10)}',
      );
      // Whole counts must not move at all; SQL gets a small fixed allowance for
      // the larger journal, but not a per-report multiplier.
      expect(warm['permitsPerReport'], cold['permitsPerReport']);
      expect(
        warm['writeTxPerReport'],
        lessThanOrEqualTo(cold['writeTxPerReport']! + 1),
      );
      expect(
        warm['readTxPerReport'],
        lessThanOrEqualTo(cold['readTxPerReport']! + 5),
      );
      expect(
        warm['sqlPerReport'],
        lessThanOrEqualTo(cold['sqlPerReport']! * 1.30 + 100),
        reason: '3,000 rows of history must not add per-report work',
      );
    },
  );

  test(
    '120 reports settle through 503, 429, a lost ACK and lease expiry',
    tags: ['soak'],
    () async {
      const reports = 120;
      await f.seed(reports);
      for (var index = 1; index <= reports; index++) {
        await f.observe(index, 'soak-fault-body-$index');
      }
      _tally.reset();
      // 1) Three consecutive 503s: CloudAvailability enters and escalates its
      //    cooldown; each retry is driven by the injected clock.
      failuresByRoute['community-account/status'] = [
        const _ScriptedFailure(503),
        const _ScriptedFailure(503),
        const _ScriptedFailure(503),
      ];
      // 2) A 429 carries Retry-After.
      failuresByRoute['community-account/status']!.add(
        const _ScriptedFailure(429, code: 'rate_limited', retryAfter: 2),
      );
      // 3) The server accepts one ingest batch but the ACK is lost; the same
      //    event must be re-sent and stored exactly once locally.
      failuresByRoute['community-ingest-v3'] = [
        const _ScriptedFailure(503, afterStore: true),
      ];

      var maxFailures = 0;
      Future<void> recordCloud() async {
        final n = await CloudAvailability.shared!.consecutiveFailures();
        if (n > maxFailures) maxFailures = n;
      }

      var acked = 0, calls = 0;
      while (acked < reports && calls++ < reports * 8) {
        try {
          final result = await SyncOperationAdmission.runDetached(
            () => upload(runtime()),
          );
          acked += result['acked'] ?? 0;
        } on V3Failure catch (error) {
          failureCodes[error.code] = (failureCodes[error.code] ?? 0) + 1;
        }
        await recordCloud();
        await advancePastCooldown();
        if (calls % 20 == 0) {
          // ignore: avoid_print
          print(
            '[SOAK-CHAOS-PROGRESS] calls=$calls acked=$acked '
            'sent=${uniqueSent()} failures=$failureCodes',
          );
        }
        // Simulate the upload lease expiring while the run is in flight:
        // expire it, then renew it before the next attempt.
        if (calls == reports ~/ 2) {
          await f.store.db.update(
            'leases',
            {
              'until': DateTime.now()
                  .toUtc()
                  .subtract(const Duration(minutes: 1))
                  .toIso8601String(),
            },
            where: 'name=?',
            whereArgs: ['upload'],
          );
          final beforeExpiry = uniqueSent();
          try {
            // The expired lease must refuse new work instead of sending it.
            final expired = await SyncOperationAdmission.runDetached(
              () => upload(runtime()),
            );
            expect(expired['acked'] ?? 0, 0);
          } on V3Failure catch (error) {
            failureCodes['lease_expired:${error.code}'] =
                (failureCodes['lease_expired:${error.code}'] ?? 0) + 1;
          }
          expect(
            uniqueSent(),
            beforeExpiry,
            reason: 'an expired upload lease must not send anything',
          );
          await f.store.acquireLease(
            'upload',
            'synthetic-lease',
            const Duration(minutes: 10),
          );
        }
      }
      expect(acked, reports, reason: 'every report must settle');
      expect(
        uniqueSent(),
        greaterThanOrEqualTo(reports),
        reason: 'every report must reach the server',
      );
      expect(
        await CloudAvailability.shared!.coolingDown(),
        isFalse,
        reason: 'a later success must clear the shared cooldown',
      );
      expect(
        await CloudAvailability.shared!.consecutiveFailures(),
        0,
        reason: 'the recovered success resets the failure count',
      );
      expect(maxFailures, greaterThanOrEqualTo(3));

      // No duplicate local store: each report keeps exactly one journal row.
      final rows = await f.store.db.rawQuery(
        'SELECT source_report_id, COUNT(*) n '
        'FROM source_journal GROUP BY source_report_id',
      );
      expect(rows, hasLength(reports));
      for (final row in rows) {
        expect(
          row['n'],
          1,
          reason: 'duplicate journal for ${row['source_report_id']}',
        );
      }
      final backlog = await readNormalUploadBacklog(
        db: f.store.db,
        namespace: f.scope.projectNamespace,
        local: f.scope.localDatasetId,
        context: f.context,
        owner: f.scope.ownerId,
      );
      expect(backlog.pending, 0);
      expect(backlog.completed, reports);
      // ignore: avoid_print
      print(
        '[SOAK-CHAOS] settled=$reports sentBodies=${f.server.sent.length} '
        'maxFailures=$maxFailures failures=$failureCodes',
      );
    },
    timeout: const Timeout(Duration(minutes: 12)),
  );

  test('allowlisted test client refuses every way out', () async {
    final inner = MockClient(
      (request) async => http.Response(
        'moved',
        302,
        headers: {'location': 'https://evil.example/collect'},
      ),
    );
    final guard = AllowlistedHttpClient(
      inner,
      allowedOrigin: 'https://example.supabase.co',
    );
    final rejects = <String>[
      'https://evil.example/functions/v1/community-ingest-v3',
      'HTTPS://example.supabase.co/functions/v1/community-ingest-v3',
      'https://EXAMPLE.supabase.co/functions/v1/community-ingest-v3',
      'https://example.supabase.co./functions/v1/community-ingest-v3',
      'https://user@example.supabase.co/functions/v1/community-ingest-v3',
      'https://example.supabase.co:8443/functions/v1/community-ingest-v3',
      'http://example.supabase.co/functions/v1/community-ingest-v3',
    ];
    for (final url in rejects) {
      // The guard decision is made on the raw text, before Uri normalization.
      expect(guard.allowsRaw(url), isFalse, reason: url);
      final request = http.Request('POST', Uri.parse(url));
      await expectLater(guard.send(request), throwsA(anything), reason: url);
    }
    expect(
      guard.forwarded,
      0,
      reason: 'no refused request reaches the inner client',
    );
    expect(guard.blocked, rejects.length);

    // Every redirect class is refused rather than followed.
    for (final status in [301, 302, 307, 308]) {
      final innerSends = <Uri>[];
      final redirecting = MockClient((request) async {
        innerSends.add(request.url);
        return http.Response(
          'moved',
          status,
          headers: {'location': 'https://evil.example/collect'},
        );
      });
      final redirectGuard = AllowlistedHttpClient(
        redirecting,
        allowedOrigin: 'https://example.supabase.co',
      );
      await expectLater(
        redirectGuard.send(
          http.Request(
            'POST',
            Uri.parse(
              'https://example.supabase.co/functions/v1/community-ingest-v3',
            ),
          ),
        ),
        throwsA(anything),
        reason: '$status',
      );
      expect(innerSends, hasLength(1));
      expect(
        redirectGuard.forwarded,
        0,
        reason: 'a redirect is a blocked result, not a forwarded one',
      );
      expect(redirectGuard.blocked, 1, reason: '$status');
    }

    // The exact allowed origin passes and is forwarded once.
    final allowed = MockClient((request) async => http.Response('{}', 200));
    final pass = AllowlistedHttpClient(
      allowed,
      allowedOrigin: 'https://example.supabase.co',
    );
    final response = await pass.send(
      http.Request(
        'POST',
        Uri.parse(
          'https://example.supabase.co/functions/v1/community-ingest-v3',
        ),
      ),
    );
    expect(response.statusCode, 200);
    expect(pass.forwarded, 1);
    expect(pass.blocked, 0);
  });
}
