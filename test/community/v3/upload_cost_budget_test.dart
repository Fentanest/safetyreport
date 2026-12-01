// Upload cost budget (D310): counts per report, not time. Measures the writes,
// reads, statements, native permits, sharing checks and secure-storage reads
// one upload of N reports costs in both modes.
import 'dart:async';
import 'package:safetyreport/community/community_store.dart' show isoUtc;
import 'package:safetyreport/community/upload/staging_status_view.dart';
import 'package:safetyreport/community/cloud_availability.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:community_attestation/community_attestation.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/v3/app_runtime.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/normal_backlog.dart';
import 'package:safetyreport/widgets/community_upload_panel.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import 'normal_source_fixture.dart';
import 'panel_backlog_fixture.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/community/auth/fence_facts.dart';
import 'package:safetyreport/community/v3/product_authority.dart'
    show NormalProductAuthority;
import 'package:safetyreport/community/v3/app_runtime.dart'
    show V3AppRuntime;
import 'package:safetyreport/services/file_storage.dart';
import 'package:sqflite_common/sqflite_logger.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' show databaseFactoryFfi;
import 'upload_test.dart' as wire;
import '../auth/auth_fence_fixture.dart';
import '../fake_account.dart';
import '../ownership/common_status_test.dart' as ownership;
import '../../support/capture_judge.dart';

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

class CountingSharing extends SharingStatusService {
  CountingSharing(this.inner);
  final SharingStatusService inner;
  int checks = 0;
  @override
  Future<SharingStatus> check() {
    checks++;
    return inner.check();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Statement counter over the community store connection.
class Tally {
  int statements = 0, writeTx = 0, readTx = 0, autocommitWrites = 0;
  int panelReads = 0;
  void Function(SqfliteLoggerSqlEvent)? onPanelRead;
  final _openWrites = <int, bool>{};
  void reset() {
    statements = writeTx = readTx = autocommitWrites = panelReads = 0;
    _openWrites.clear();
  }

  static bool _isWrite(String sql) => RegExp(
    r'^\s*(INSERT|UPDATE|DELETE|REPLACE)',
    caseSensitive: false,
  ).hasMatch(sql);

  void onEvent(SqfliteLoggerEvent e) {
    if (e is SqfliteLoggerBatchEvent) {
      statements += e.operations.length;
      final tx = e.transactionId;
      final writes = e.operations.any((o) => _isWrite(o.sql));
      if (tx == null) {
        if (writes) autocommitWrites++;
      } else if (writes) {
        _openWrites[tx] = true;
      }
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
    if (Zone.current[_panelSql] == true) {
      panelReads++;
      onPanelRead?.call(e);
    }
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

final _panelSql = Object();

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

final tally = Tally();
late CountingSharing countingSharing;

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
    f = NormalSourceFixture()
      ..communityFactory = DatabaseStorage.decorateFactory(
        databaseFactoryFfi,
        // Public test API pinned by pubspec.lock; it only observes statements.
        // ignore: experimental_member_use
        (coordinated) => SqfliteDatabaseFactoryLogger(
          coordinated,
          options: SqfliteLoggerOptions(
            type: SqfliteDatabaseFactoryLoggerType.all,
            log: tally.onEvent,
          ),
        ),
      );
    await f.open();
    countingSharing = CountingSharing(f.sharing);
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
    sharing: inject ? countingSharing : null,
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

  int sentEvents() =>
      f.server.sent.fold<int>(0, (a, r) => a + (r['events'] as List).length);

  Future<Map<String, num>> measure(String mode, int n) async {
    await f.seed(n);
    for (var i = 1; i <= n; i++) {
      await f.observe(i, 'body-$i');
    }
    tally.reset();
    countingSharing.checks = 0;
    auth.identityReads = 0;
    FenceFacts.debugWindows = FenceFacts.debugMisses = 0;
    FenceFacts.debugHits = FenceFacts.debugDirect = 0;
    NormalProductAuthority.debugAtomics = 0;
    NormalProductAuthority.debugVerifies = 0;
    V3AppRuntime.debugVerifyLeaseRenewals = 0;
    final clock = Stopwatch()..start();
    final permitsBefore = units.port.begin;
    Future<void> loop(SyncSqlParticipation? permit) async {
      var calls = 0;
      while (sentEvents() < n && calls++ < n + 5) {
        await SyncOperationAdmission.runDetached(
          () => upload(runtime(participation: permit)),
        );
      }
    }
    if (mode == 'independent') {
      await loop(null);
    } else {
      await SyncOperationAdmission.runPersonal(
        () => SyncEngine.withCollectionUploadPump(
          sharing: personalOnlyInTest,
          () async {
            expectedCollector =
                (await f.store.leaseRow('personal_sync'))!['owner'] as String;
            final permit = SyncOperationAdmission.issueSqlParticipation()!;
            // Count only the upload, not the collector's own admission.
            tally.reset();
            FenceFacts.debugWindows = FenceFacts.debugMisses = 0;
            FenceFacts.debugHits = FenceFacts.debugDirect = 0;
            await loop(permit);
          },
        ),
        null,
        openStore: () async => f.store,
      );
      expectedCollector = null;
    }
    expect(sentEvents(), n);
    return {
      'writeTx': tally.writeTx + tally.autocommitWrites,
      'readTx': tally.readTx,
      'sql': tally.statements,
      'permits': units.port.begin - permitsBefore,
      'sharing': countingSharing.checks,
      'identity': auth.identityReads,
      'atomics': NormalProductAuthority.debugAtomics,
      'verifies': NormalProductAuthority.debugVerifies,
      'windows': FenceFacts.debugWindows,
      'fenceReadsInWindows': FenceFacts.debugMisses,
      'fenceReadsRemembered': FenceFacts.debugHits,
      'fenceReadsOutside': FenceFacts.debugDirect,
      'renewals': V3AppRuntime.debugVerifyLeaseRenewals,
      'seconds': clock.elapsedMilliseconds / 1000,
    };
  }

  // Per-report budget after the fix (D310). Counts, not time: each value is
  // the slope (N=5 minus N=1)/4. The only time-driven count is current()'s
  // lease renewal (at most one per 15 s by design); its writes are subtracted
  // with their own measured count and bounded separately.
  //
  // Bounds = the measured slopes on this branch (d0b7727d; three runs gave the
  // same values, renewals 0) plus a small margin:
  // - transactions, native permits, sharing checks and identity reads: no
  //   margin. They are whole counts and do not vary; one more per report is
  //   one more fenced write, verify() or check — the regression this guards.
  // - statements: + 9. That is less than one more fence window per report
  //   (about 9.4 distinct fence reads per window) and far less than one more
  //   verify() per report (3 windows, 30+ statements).
  // To be re-set to the measured values on the integration head.
  const budget = {
    'participating': {
      'writeTx': 8,
      'readTx': 33,
      // 1,531 measured (runSql keeps its own scope pre-check, its contract —
      // sync_sql_participation_test).
      'sql': 1531 + 9,
      'permits': 11,
      'sharing': 41,
      'identity': 37,
    },
    'independent': {
      'writeTx': 30,
      'readTx': 33,
      'sql': 1451 + 9,
      'permits': 11,
      'sharing': 41,
      'identity': 37,
    },
  };
  // Extra cost of ONE time-driven renewal (an atomic): write transactions
  // (independent: + personal_sync acquire and release), statements, permits.
  const perRenewal = {
    'participating': {'writeTx': 1, 'sql': 60, 'permits': 1, 'sharing': 1},
    'independent': {'writeTx': 3, 'sql': 80, 'permits': 1, 'sharing': 1},
  };
  final measured = <String, Map<int, Map<String, num>>>{};
  Future<({
    int controlMs,
    int mountedMs,
    int controlSql,
    int mountedSql,
    int panelReads,
  })> measureMountedPanel(WidgetTester tester) async {
    late Zone real;
    Future<({Duration elapsed, int statements, int panelReads})>
    firstSubmission(int index, {Future<void> Function()? startPanel}) async {
      await f.observe(index, 'panel benchmark $index');
      final watch = Stopwatch()..start();
      final before = tally.statements;
      final beforePanel = tally.panelReads;
      ({Duration elapsed, int statements, int panelReads})? first;
      onRoute = (route) {
        if (route == 'community-ingest-v3') {
          first ??= (
            elapsed: watch.elapsed,
            statements: tally.statements - before,
            panelReads: tally.panelReads - beforePanel,
          );
        }
      };
      try {
        await startPanel?.call();
        final result = await upload(runtime());
        expect(result['acked'], 1);
        expect(
          first,
          isNotNull,
          reason: 'the real request reached the HTTP transport',
        );
        return first!;
      } finally {
        onRoute = null;
      }
    }

    late ({Duration elapsed, int statements, int panelReads}) control;
    await tester.runAsync(() async {
      real = Zone.current;
      await f.seed(4);
      await seedPanelBacklog(f, 3000, includeAwaiting: false);
      await firstSubmission(
        1,
      ); // Warm the same real uploader and SQLite connection.
      control = await firstSubmission(2);
    });
    final admitted = Completer<void>.sync(), startRead = Completer<void>.sync();
    final sqlStarted = Completer<void>.sync();
    final panelWatch = Stopwatch();
    final queryMicros = <String, int>{};
    tally.onPanelRead = (event) {
      final kind = event.sql.contains('w.origin')
          ? 'lineage'
          : event.sql.contains('WITH wanted(key, payload)')
          ? 'state'
          : event.sql.contains('source_journal')
          ? 'journal'
          : 'schema';
      queryMicros.update(kind, (value) => value + (event.sw?.elapsedMicroseconds ?? 0),
          ifAbsent: () => event.sw?.elapsedMicroseconds ?? 0);
      if (!sqlStarted.isCompleted) sqlStarted.complete();
    };
    late Future<CommunityPanelData> panelRead;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CommunityUploadPanelHost(
            sharing: UploadPanelSharingReady(f.sharing),
            loader: ({CommunityServerUploadClient? serverClient}) {
              panelRead = real.run(() => runZoned(() async {
                if (!admitted.isCompleted) admitted.complete();
                await startRead.future;
                panelWatch.start();
                final data = await readNormalUploadBacklog(
                  db: f.store.db,
                  namespace: f.scope.projectNamespace,
                  local: f.scope.localDatasetId,
                  context: f.context,
                  owner: f.scope.ownerId,
                );
                panelWatch.stop();
                return CommunityPanelData(
                  clientMode: false,
                  pending: data.pending,
                );
              }, zoneValues: {_panelSql: true}));
              return panelRead;
            },
          ),
        ),
      ),
    );
    late ({Duration elapsed, int statements, int panelReads}) withPanel;
    try {
      await tester.runAsync(() => admitted.future);
      withPanel = (await tester.runAsync(
          () => firstSubmission(3, startPanel: () async {
            startRead.complete();
            await sqlStarted.future;
          }),
      ))!;
      final data = (await tester.runAsync(() => panelRead))!;
      expect(data.pending, greaterThanOrEqualTo(500));
    } finally {
      if (!startRead.isCompleted) real.run(startRead.complete);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() => panelRead);
      await tester.pump();
      tally.onPanelRead = null;
    }
    final after = (await tester.runAsync(() => firstSubmission(4)))!;
    final controlMs = [
      control.elapsed.inMilliseconds,
      after.elapsed.inMilliseconds,
    ].reduce((a, b) => a > b ? a : b);
    final controlSql = control.statements > after.statements
        ? control.statements
        : after.statements;
    // ignore: avoid_print
    print(
      '[PANEL] control=${control.elapsed.inMilliseconds}/${after.elapsed.inMilliseconds}ms '
      'mounted=${withPanel.elapsed.inMilliseconds}ms; '
      'statements=${control.statements}/${after.statements}/${withPanel.statements}; '
      'panel before first post=${withPanel.panelReads}; '
      'panel read=${panelWatch.elapsedMilliseconds}ms; db us=$queryMicros',
    );
    return (
      controlMs: controlMs,
      mountedMs: withPanel.elapsed.inMilliseconds,
      controlSql: controlSql,
      mountedSql: withPanel.statements,
      panelReads: withPanel.panelReads,
    );
  }

  for (final completed in [867, 3258]) {
    test(
      'S20 panel reads 3258 large observations with $completed completed',
      () async {
        await seedPanelBacklog(f, 3258, realisticCompletedCount: completed);
        final snapshot =
            (await f.store.db.rawQuery(
                  'SELECT MIN(length(CAST(raw_event_json AS BLOB))) n FROM source_journal',
                )).single['n']!
                as int;
        expect(snapshot, greaterThanOrEqualTo(6700));
        final plan = await f.store.db.rawQuery(
          '''
        EXPLAIN QUERY PLAN SELECT j.event_id,j.source_report_id,j.source_revision,
          j.captured_at,j.personal_save_state,j.blocked_reason
        FROM source_journal j WHERE j.project_namespace=? AND j.local_dataset_id=?
        AND j.dataset_key=? AND j.contributor_fingerprint=? AND j.consent_grant_id=?
        AND j.source_report_id>? AND NOT EXISTS(SELECT 1 FROM source_journal newer
          WHERE newer.project_namespace=j.project_namespace AND newer.local_dataset_id=j.local_dataset_id
          AND newer.dataset_key=j.dataset_key AND newer.contributor_fingerprint=j.contributor_fingerprint
          AND newer.consent_grant_id=j.consent_grant_id AND newer.source_report_id=j.source_report_id
          AND newer.source_revision>j.source_revision)
        ORDER BY j.source_report_id COLLATE BINARY LIMIT 256
      ''',
          [
            f.scope.projectNamespace,
            f.scope.localDatasetId,
            f.scope.datasetKey,
            f.context['contributor_fingerprint'],
            f.scope.consentGrantId,
            '',
          ],
        );
        expect(
          plan.where(
            (row) =>
                (row['detail'] as String).contains('normal_journal_source'),
          ),
          hasLength(2),
        );
        final clock = Stopwatch()..start();
        final readings = <int>[];
        for (var i = 0; i < 3; i++) {
          clock.reset();
          final result = await readNormalUploadBacklog(
            db: f.store.db,
            namespace: f.scope.projectNamespace,
            local: f.scope.localDatasetId,
            context: f.context,
            owner: f.scope.ownerId,
          );
          readings.add(clock.elapsedMilliseconds);
          expect(
            (
              result.owed,
              result.pending,
              result.completed,
              result.published,
              result.awaitingPersonalSave,
              result.blocked,
              result.unconfirmed,
              result.oldest,
            ),
            (
              3258,
              3258 - completed,
              completed,
              completed,
              0,
              0,
              0,
              completed == 3258 ? null : '2026-11-20T12:00:00.000Z',
            ),
          );
        }
        clock.reset();
        final last = await readV3LastStorageConfirmation(
          f.store.db,
          owner: f.scope.ownerId,
          local: f.scope.localDatasetId,
          context: f.context,
        );
        final lastStorageMs = clock.elapsedMilliseconds;
        expect(
          last,
          isoUtc(
            DateTime.fromMillisecondsSinceEpoch(
              1795176000000 + completed - 1,
              isUtc: true,
            ),
          ),
        );
        final median = (readings.toList()..sort())[1];
        // ignore: avoid_print
        print(
          'S20 completed=$completed backlogMs=$readings medianMs=$median '
          'lastStorageMs=$lastStorageMs minimumBodyBytes=$snapshot plan=$plan',
        );
        expect(median, lessThanOrEqualTo(1000));
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );
  }

  testWidgets(
    'a mounted 3,000-row panel stays within the first-submission SQL budget',
    (tester) async {
      final panel = await measureMountedPanel(tester);
      // Three separately captured upload rows add one journal page.
      expect(panel.panelReads, inInclusiveRange(1, 66));
      expect(panel.mountedSql, lessThanOrEqualTo(panel.controlSql + 96));
    },
  );

  testWidgets(
    'a mounted 3,000-row panel keeps the first V3 submission in the control latency band',
    (tester) async {
      final panel = await measureMountedPanel(tester);
      expect(
        panel.mountedMs,
        lessThanOrEqualTo((panel.controlMs * 1.35).ceil() + 100),
      );
    },
    tags: ['perf'],
  );

  for (final mode in ['participating', 'independent']) {
    for (final n in [1, 5]) {
      test('cost $mode n=$n', () async {
        final m = await measure(mode, n);
        (measured[mode] ??= {})[n] = m;
        // ignore: avoid_print
        print('[COST] $mode n=$n $m');
        expect(
          m['renewals']!,
          lessThanOrEqualTo((m['seconds']! / 15).ceil() + 1),
          reason: 'current() renews the lease at most once per 15 s',
        );
      }, timeout: const Timeout(Duration(minutes: 5)));
    }
    test('per-report budget $mode', () {
      final a = measured[mode]![1]!, b = measured[mode]![5]!;
      num slope(String k) => (b[k]! - a[k]!) / 4;
      final renewals = slope('renewals');
      for (final entry in budget[mode]!.entries) {
        final allowance =
            (perRenewal[mode]![entry.key] ?? 0) * (renewals > 0 ? renewals : 0);
        expect(
          slope(entry.key),
          lessThanOrEqualTo(entry.value + allowance),
          reason: '$mode ${entry.key} per report (renewals/report $renewals)',
        );
      }
    });
  }
}
