// Upload cost budget (D310): counts per report, not time. Measures the writes,
// reads, statements, native permits, sharing checks and secure-storage reads
// one upload of N reports costs in both modes.
import 'dart:async';
import 'package:safetyreport/community/community_store.dart' show isoUtc;
import 'package:safetyreport/community/upload/staging_status_view.dart';
import 'package:safetyreport/community/cloud_availability.dart';
import 'package:safetyreport/community/capture/community_capture.dart';
import 'package:safetyreport/community/capture/raw_capture_source.dart';
import 'package:safetyreport/community/capture/raw_ingest.dart'
    show compactRawEvent;
import 'package:safetyreport/community/capture/report_adapter.dart';
import 'package:safetyreport/community/capture/supplement_recapture.dart';
import 'package:safetyreport/community/v3/capture_retry_policy.dart';
import 'package:safetyreport/services/raw_detail.dart';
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
import 'package:safetyreport/community/v3/legacy_outbox.dart';
import 'package:safetyreport/community/v3/normal_backlog.dart';
import 'package:safetyreport/community/v3/normal_capture_bridge.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';
import 'package:safetyreport/community/v3/persistence.dart' show SqlV3State;
import 'package:safetyreport/community/v3/source_queue.dart';
import 'package:safetyreport/widgets/community_upload_panel.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import 'package:sqflite/sqflite.dart' show ConflictAlgorithm;
import 'normal_source_fixture.dart';
import 'panel_backlog_fixture.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/community/auth/fence_facts.dart';
import 'package:safetyreport/community/v3/product_authority.dart'
    show NormalProductAuthority;
import 'package:safetyreport/community/v3/app_runtime.dart' show V3AppRuntime;
import 'package:safetyreport/services/file_storage.dart';
import 'package:sqflite_common/sqflite_logger.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' show databaseFactoryFfi;
import 'upload_test.dart' as wire;
import '../auth/auth_fence_fixture.dart';
import '../fake_account.dart';
import '../ownership/common_status_test.dart' as ownership;
import '../../support/capture_judge.dart';

/// A saved observation whose stored body has a completed official status, so
/// the offline recapture reparse is still eligible.
Future<Map<String, Object?>> observeEligible(
  NormalSourceFixture f,
  int index,
) async {
  final sourceId = f.id(index);
  f.now = f.now.add(const Duration(seconds: 3));
  final prepared = prepareRawDetail({
    'result': {
      'C_NO': sourceId,
      'C_NOW': 10,
      'answers': <Object?>[],
      'synthetic': 'cost body $index',
    },
  });
  final raw = <String, Object?>{
    'ID': sourceId,
    'raw_zlib': compressRawDetail(prepared.canonical),
    'raw_sha256': prepared.sha256,
    'raw_size': prepared.canonical.length,
    'fetched_at': f.now.toIso8601String(),
    'source': 'crawl',
  };
  final fields = (await f.personal.query(
    'reports',
    where: 'ID=?',
    whereArgs: [sourceId],
  )).single;
  final snapshot = await rawSnapshotIfReady(
    f.store,
    RawDetailUpsert(
      zlib: raw['raw_zlib'] as Uint8List,
      sha256: raw['raw_sha256'] as String,
      size: raw['raw_size'] as int,
      fetchedAt: raw['fetched_at'] as String,
      source: raw['source'] as String,
    ),
    fields,
  );
  final report = reportFromStoredSnapshot(sourceId, fields, snapshot!);
  final input = buildReportAdapterInput(
    report,
    (fields['entry_value'] ?? '').toString(),
    photoFirstCapture: fields['사진_첫촬영'] as String?,
    photoLastCapture: fields['사진_끝촬영'] as String?,
  );
  final result = await capture(
    input,
    sourceReportId: sourceId,
    trigger: 'realtime',
    store: f.store,
    scope: await UploadScope.read(
      projectNamespace: f.scope.projectNamespace,
      store: f.store,
    ),
    rawDetailSnapshot: snapshot,
    now: f.now,
  );
  await f.personal.transaction((tx) async {
    await tx.insert(
      'report_detail_raw',
      raw,
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await tx.insert('sync_meta', {
      'key': personalCaptureCommitKey(sourceId),
      'value': jsonEncode({
        'local_dataset_id': f.scope.localDatasetId,
        'event_id': result.eventId,
      }),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  });
  await markPersonalSave(result.eventId, true, store: f.store);
  return (await f.store.db.query(
    'source_journal',
    where: 'event_id=?',
    whereArgs: [result.eventId],
  )).single;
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

/// Counts one kind of SQL/native cost for one originating call site.
class _SiteCount {
  int permits = 0, writeTx = 0, readTx = 0;
  Map<String, int> get asMap => {
    'permits': permits,
    'writeTx': writeTx,
    'readTx': readTx,
  };
}

/// Frames that only forward a call, so the next frame names the originating
/// upload step instead.
const _transparentFrames = {
  'v3Atomic',
  'V3Upload.fence',
  'V3Upload._fenced',
  'V3AppRuntime._uploadNormal.<anonymous closure>.currentWithPermit',
  'V3AppRuntime._uploadNormal.<anonymous closure>.currentForSend',
};

final _framePattern = RegExp(r'#\d+\s+(.*?)\s+\((.*?)\)');

String _sanitizeSite(String method) {
  final dot = method.lastIndexOf('.');
  final tail = dot < 0 ? method : method.substring(dot + 1);
  return tail.replaceAll('<anonymous closure>', 'closure');
}

/// Names the upload step that owns a native permit or a transaction, from the
/// async-aware stack captured when it starts. The innermost frame that is not
/// pure plumbing is the call site; shared helpers are named by their location.
String classifyUploadSite(StackTrace stack) {
  for (final line in stack.toString().split('\n')) {
    final match = _framePattern.firstMatch(line);
    if (match == null) continue;
    final method = match.group(1)!.trim();
    final location = match.group(2)!;
    if (_isInfraFrame(method, location)) continue;
    if (_transparentFrames.contains(method)) continue;
    return _mapSite(method, location);
  }
  return 'other';
}

bool _isInfraFrame(String method, String location) {
  if (location.contains('upload_cost_budget_test.dart')) return true;
  if (location.contains('/community/auth/auth_commit_fence.dart')) return true;
  if (location.contains('/community/v3/product_authority.dart')) return true;
  if (location.contains('/services/sync_operation_admission.dart')) return true;
  if (location.contains('/community/diagnostics/runtime_diagnostics.dart')) {
    return true;
  }
  if (location.contains('/community/v3/persistence.dart') &&
      method.contains('v3Atomic')) {
    return true;
  }
  if (location.contains('/community/ownership/send_coordinator.dart') &&
      method.contains('PublicationFence.exclusive')) {
    return true;
  }
  if (location.contains('/community/v3/client.dart') &&
      (method.contains('_post.<anonymous closure>') ||
          method.contains('_post.rawStart'))) {
    return true;
  }
  if (location.contains('/community/v3/normal_source_fixture.dart')) {
    return true;
  }
  if (location.contains('/community/community_store.dart') &&
      (method.contains('CommunityStore.transaction') ||
          method.contains('CommunityStore._migrate'))) {
    return true;
  }
  if (location.startsWith('dart:') ||
      location.startsWith('package:test_api') ||
      location.startsWith('package:stack_trace') ||
      location.startsWith('package:sqflite') ||
      location.startsWith('package:synchronized')) {
    return true;
  }
  return false;
}

String _mapSite(String method, String location) {
  if (method.contains('_selectAndLink')) return '_selectAndLink';
  if (method.contains('_fenceWithPermit') ||
      method.contains('currentWithPermit')) {
    return '_fenceWithPermit';
  }
  if (method.contains('_installBatch') ||
      location.contains('upload.dart:1802:')) {
    return '_installBatch';
  }
  if (method.contains('_recordWriteAttempt')) return '_recordWriteAttempt';
  if (method.contains('_finalize')) return '_finalize';
  if (method.contains('_pollReceipts') || method.contains('_pollDueReceipts')) {
    return '_pollReceipts';
  }
  if (method.contains('acknowledge')) return 'acknowledgeSettlements';
  if (method.contains('beginStatusProbe') ||
      location.contains('client.dart:306:')) {
    return 'beginStatusProbe';
  }
  if (method.contains('_acceptSnapshot')) return '_acceptSnapshot';
  if (method.contains('OwnershipUploadGate._accept')) return '_accept';
  if (method.contains('_recordFloor')) return '_recordFloor';
  if (method.contains('pendingReuploads')) return 'pendingReuploads';
  if (method.contains('sendReadiness') ||
      method.contains('OwnershipEgress.submit.body') ||
      method.contains('currentForSend')) {
    return 'sendReadiness';
  }
  if (method.contains('LegacyOutbox.')) return 'legacy_outbox';
  if (method.contains('NormalCaptureBridge.initialize')) {
    return 'capture_bridge.initialize';
  }
  if (method.contains('NormalCaptureBridge.link')) return 'capture_bridge.link';
  if (method.contains('runId')) return 'runId';
  if (method.contains('OwnershipUploadGate.read') ||
      method.contains('OwnershipUploadGate._outside')) {
    return 'ownership.read';
  }
  if (location.contains('app_runtime.dart:929:')) return 'state.initialize';
  if (location.contains('app_runtime.dart:1065:')) return 'queue.initialize';
  if (location.contains('app_runtime.dart:1073:')) {
    return 'acknowledgeSettlements';
  }
  if (method.contains('acceptStatus') ||
      method.contains('OwnershipUploadGate.apply')) {
    return 'ownership.acceptStatus';
  }
  if (method.contains('_transition')) return '_transition';
  return _sanitizeSite(method);
}

/// Statement counter over the community store connection.
class Tally {
  int statements = 0, writeTx = 0, readTx = 0, autocommitWrites = 0;
  int panelReads = 0;
  int recaptureCandidateReads = 0;
  void Function(SqfliteLoggerSqlEvent)? onPanelRead;
  final _openWrites = <int, bool>{};
  final _beginSites = <String>[];
  final sites = <String, _SiteCount>{};
  _SiteCount _siteOf(String name) =>
      sites.putIfAbsent(name, () => _SiteCount());

  /// Every native write grant, attributed to the step that requested it.
  void recordPermit(StackTrace stack) =>
      _siteOf(classifyUploadSite(stack)).permits++;

  void reset() {
    statements = writeTx = readTx = autocommitWrites = panelReads = 0;
    recaptureCandidateReads = 0;
    _openWrites.clear();
    _beginSites.clear();
    sites.clear();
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
        if (writes) {
          autocommitWrites++;
          _siteOf(classifyUploadSite(StackTrace.current)).writeTx++;
        }
      } else if (writes) {
        _openWrites[tx] = true;
      }
      return;
    }
    if (e is! SqfliteLoggerSqlEvent) return;
    final sql = e.sql.trim().toUpperCase();
    if (sql.startsWith('BEGIN')) {
      _beginSites.add(classifyUploadSite(StackTrace.current));
      return;
    }
    if (sql.startsWith('COMMIT') || sql.startsWith('ROLLBACK')) {
      final tx = e.transactionId;
      final site = _beginSites.isEmpty ? 'other' : _beginSites.removeLast();
      if (tx != null && (_openWrites.remove(tx) ?? false)) {
        writeTx++;
        _siteOf(site).writeTx++;
      } else {
        readTx++;
        _siteOf(site).readTx++;
      }
      return;
    }
    statements++;
    if (sql.contains('R.VALUE AS RETRY_VALUE')) recaptureCandidateReads++;
    if (Zone.current[_panelSql] == true) {
      panelReads++;
      onPanelRead?.call(e);
    }
    final tx = e.transactionId;
    if (_isWrite(sql)) {
      if (tx == null) {
        autocommitWrites++;
        _siteOf(classifyUploadSite(StackTrace.current)).writeTx++;
      } else {
        _openWrites[tx] = true;
      }
    }
  }
}

final _panelSql = Object();

class _PanelReadCost {
  int queries = 0, lineages = 0, bodyRows = 0, bodyPages = 0, jsonbPages = 0;
  int hashes = 0;
  SqfliteLoggerSqlEvent? metadata;

  static final _jsonb = RegExp(r'\bjsonb\s*\(', caseSensitive: false);
  static final _bodyText = RegExp(
    r'\bjson[a-z_]*\s*\(\s*j\.raw_event_json\b',
    caseSensitive: false,
  );

  void observe(SqfliteLoggerSqlEvent event) {
    queries++;
    final sql = event.sql;
    final readsBodyText = _bodyText.hasMatch(sql);
    if (sql.contains('w.origin')) {
      lineages++;
    } else if (readsBodyText ||
        (sql.contains('WITH validated AS MATERIALIZED') &&
            sql.contains('FROM validated j'))) {
      // Any panel statement that parses the stored body is a body page. A
      // metadata query that grows a json_valid/json_extract/jsonb call on
      // j.raw_event_json therefore fails the expected bodyPages count.
      bodyPages++;
      bodyRows += (event.result as List).length;
      if (sql.contains('WITH validated AS MATERIALIZED') &&
          sql.contains('jsonb(j.raw_event_json)') &&
          sql.contains('FROM validated j') &&
          _jsonb.allMatches(sql).length == 1) {
        jsonbPages++;
      }
    } else if (sql.contains('ORDER BY j.source_report_id COLLATE BINARY')) {
      metadata ??= event;
    }
  }

  @override
  String toString() =>
      'sql=$queries lineage=$lineages bodyRows=$bodyRows '
      'bodyPages=$bodyPages jsonbPages=$jsonbPages hashes=$hashes';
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
    tally.recordPermit(StackTrace.current);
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
  int sessionIssues = 0;
  String? lock;
  String? expectedCollector;
  Completer<void>? holdRaw;
  late Completer<void> rawStarted;
  setUp(() async {
    NormalObservation.debugResetAlternateWireHashCache();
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
    sessionIssues = 0;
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
    NormalObservation.debugResetAlternateWireHashCache();
  });
  V3AppRuntime runtime({
    bool inject = true,
    SyncSqlParticipation? participation,
    Future<bool> Function()? isRebuildBlocked,
  }) => V3AppRuntime.forTesting(
    auth: auth,
    identity: (owner: NormalSourceFixture.owner, loginEpoch: 'work-log-scope'),
    client: client,
    api: api,
    store: f.store,
    sharing: inject ? countingSharing : null,
    participation: participation,
    isRebuildBlocked: isRebuildBlocked,
    testUploadSession: () async {
      expect(AuthExecutionContext.current, isNotNull);
      sessionIssues++;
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

  // Call-site decomposition of the same slice: per-report slope of native
  // permits, write transactions and read transactions per originating step.
  final siteMeasured = <String, Map<int, Map<String, Map<String, int>>>>{};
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
    (siteMeasured[mode] ??= {})[n] = {
      for (final entry in tally.sites.entries) entry.key: entry.value.asMap,
    };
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
  // writeTx/permits are the measured slopes on this branch after Q4 (issue 128
  // read-first 4 sites + 20-row receipt batch) AND S4 (issue 63 in-tx
  // personal_sync lease for independent writes) — see the [SITES] table this
  // test prints: participating 7.00/8.00, independent 8.00/8.00 (in tests
  // `fixedRunId == null` so `runId` adds 1 writeTx; in production
  // `fixedRunId != null` so 0). Q4 removed the empty write transactions at
  // `_accept`, `beginStatusProbe` and the receipts answer; S4 folded the
  // independent `personal_sync` acquire+release into the single exclusive write
  // transaction, dropping independent `writeTx` from 23 to 8 (baseline 30 → 8,
  // -73.3%) and `sql` from 1,451 to 1,339. No margin on transaction/permit
  // counts: one more per report is one more fenced write, verify() or check —
  // the regression this guards.
  //
  // - transactions, native permits, sharing checks and identity reads: no
  //   margin. They are whole counts and do not vary; one more per report is
  //   one more fenced write, verify() or check — the regression this guards.
  // - statements: + 9. That is less than one more fence window per report
  //   (about 9.4 distinct fence reads per window) and far less than one more
  //   verify() per report (3 windows, 30+ statements).
  const budget = {
    'participating': {
      'writeTx': 7,
      'readTx': 33,
      // 1,531 measured (runSql keeps its own scope pre-check, its contract —
      // sync_sql_participation_test).
      'sql': 1531 + 9,
      'permits': 8,
      'sharing': 41,
      'identity': 37,
    },
    'independent': {
      'writeTx': 8,
      'readTx': 31,
      'sql': 1339 + 9,
      'permits': 8,
      'sharing': 41,
      'identity': 37,
    },
  };
  // Extra cost of ONE time-driven renewal (an atomic): write transactions
  // (S4 folds independent personal_sync acquire+release into the same tx),
  // statements, permits.
  const perRenewal = {
    'participating': {'writeTx': 1, 'sql': 60, 'permits': 1, 'sharing': 1},
    'independent': {'writeTx': 1, 'sql': 60, 'permits': 1, 'sharing': 1},
  };
  final measured = <String, Map<int, Map<String, num>>>{};
  Future<
    ({
      int controlMs,
      int mountedMs,
      int controlSql,
      int mountedSql,
      int panelReads,
    })
  >
  measureMountedPanel(WidgetTester tester) async {
    late Zone real;
    var sequence = 0;
    Future<({Duration elapsed, int statements, int panelReads})>
    firstSubmission({Future<void> Function()? startPanel}) async {
      final index = ++sequence;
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

    // A control sample: one submission with no panel mounted. It runs after
    // the previous mounted host was unmounted, so no panel read overlaps it.
    Future<({Duration elapsed, int statements, int panelReads})> controlRun() =>
        firstSubmission();

    final panelReadMicros = <String, int>{};
    var panelReadMs = 0;
    // One mounted sample: mount the panel host, let it start the 3,000-row
    // read, and run one submission while that read is in flight (the same
    // product path as the app: panel mounted, first V3 submission goes out).
    Future<({Duration elapsed, int statements, int panelReads})>
    mountedSubmission() async {
      final admitted = Completer<void>.sync();
      final startRead = Completer<void>.sync();
      final sqlStarted = Completer<void>.sync();
      final panelWatch = Stopwatch();
      var loaderCalled = false;
      late Future<CommunityPanelData> panelRead;
      tally.onPanelRead = (event) {
        final kind = event.sql.contains('w.origin')
            ? 'lineage'
            : event.sql.contains('WITH wanted(key, payload)')
            ? 'state'
            : event.sql.contains('source_journal')
            ? 'journal'
            : 'schema';
        panelReadMicros.update(
          kind,
          (value) => value + (event.sw?.elapsedMicroseconds ?? 0),
          ifAbsent: () => event.sw?.elapsedMicroseconds ?? 0,
        );
        if (!sqlStarted.isCompleted) sqlStarted.complete();
      };
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: CommunityUploadPanelHost(
                sharing: UploadPanelSharingReady(f.sharing),
                loader: ({CommunityServerUploadClient? serverClient}) {
                  loaderCalled = true;
                  panelRead = real.run(
                    () => runZoned(() async {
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
                    }, zoneValues: {_panelSql: true}),
                  );
                  return panelRead;
                },
              ),
            ),
          ),
        );
        await tester.runAsync(() => admitted.future);
        final sample = (await tester.runAsync(
          () => firstSubmission(
            startPanel: () async {
              startRead.complete();
              await sqlStarted.future;
            },
          ),
        ))!;
        final data = (await tester.runAsync(() => panelRead))!;
        expect(data.pending, greaterThanOrEqualTo(500));
        return sample;
      } finally {
        if (!startRead.isCompleted) real.run(startRead.complete);
        await tester.pumpWidget(const SizedBox.shrink());
        if (loaderCalled) await tester.runAsync(() => panelRead);
        await tester.pump();
        panelReadMs += panelWatch.elapsedMilliseconds;
        tally.onPanelRead = null;
      }
    }

    // Three alternating pairs (issue 169). One sample cannot tell a product
    // regression from a host load spike that lands on that sample alone, and
    // the old shape compared one mounted sample against two controls. Now a
    // spike can hit at most one sample of one side, and alternating the order
    // keeps slow drift over the run from loading one side only. The 1.35x +
    // 100 ms band itself is unchanged; only the statistic is (median of three
    // per side, so one outlier per side cannot decide the result).
    const pairs = 3;
    final controls = <({Duration elapsed, int statements, int panelReads})>[];
    final mounted = <({Duration elapsed, int statements, int panelReads})>[];
    await tester.runAsync(() async {
      real = Zone.current;
      await f.seed(1 + pairs * 2);
      await seedPanelBacklog(f, 3000, includeAwaiting: false);
      await firstSubmission(); // Warm the same real uploader and SQLite connection.
    });
    for (var pair = 0; pair < pairs; pair++) {
      if (pair.isEven) {
        controls.add((await tester.runAsync(controlRun))!);
        mounted.add(await mountedSubmission());
      } else {
        mounted.add(await mountedSubmission());
        controls.add((await tester.runAsync(controlRun))!);
      }
    }

    int medianOf(List<int> values) {
      final sorted = [...values]..sort();
      return sorted[sorted.length ~/ 2];
    }

    final controlMs = medianOf([
      for (final sample in controls) sample.elapsed.inMilliseconds,
    ]);
    final mountedMs = medianOf([
      for (final sample in mounted) sample.elapsed.inMilliseconds,
    ]);
    // Counts are exact, not timed, so keep the strictest sample on each side
    // (the SQL budget test's `mountedSql <= controlSql + 96` stays as strict).
    int highest(List<int> values) => values.reduce((a, b) => a > b ? a : b);
    final controlSql = highest([
      for (final sample in controls) sample.statements,
    ]);
    final mountedSql = highest([
      for (final sample in mounted) sample.statements,
    ]);
    final panelReads = highest([
      for (final sample in mounted) sample.panelReads,
    ]);
    // ignore: avoid_print
    print(
      '[PANEL] control=${controls.map((s) => s.elapsed.inMilliseconds).join('/')}ms '
      '(median $controlMs) '
      'mounted=${mounted.map((s) => s.elapsed.inMilliseconds).join('/')}ms '
      '(median $mountedMs); '
      'statements=${controls.map((s) => s.statements).join('/')} vs '
      '${mounted.map((s) => s.statements).join('/')}; '
      'panel before first post=${mounted.map((s) => s.panelReads).join('/')}; '
      'panel read=${panelReadMs}ms; db us=$panelReadMicros',
    );
    return (
      controlMs: controlMs,
      mountedMs: mountedMs,
      controlSql: controlSql,
      mountedSql: mountedSql,
      panelReads: panelReads,
    );
  }

  test(
    'twenty stuck supplements use one candidate read and one session',
    () async {
      const n = 20;
      await f.seed(n);
      for (var index = 1; index <= n; index++) {
        final row = await observeEligible(f, index);
        await f.personal.update(
          'reports',
          {'사진_촬영수': 0},
          where: 'ID=?',
          whereArgs: [f.id(index)],
        );
        final compact = compactRawEvent(row['raw_event_json'] as String)!;
        await f.store.db.transaction((tx) async {
          await tx.delete(
            'outbox',
            where: 'event_id=?',
            whereArgs: [row['event_id']],
          );
          await tx.update(
            'source_journal',
            {
              'raw_event_json': compact,
              'ack_status': 'stored',
              'receipt_id': 'legacy-$index',
              'acked_at': f.now.toIso8601String(),
            },
            where: 'event_id=?',
            whereArgs: [row['event_id']],
          );
        });
        await f.state.write('${f.bridge.retryPrefix}${row['event_id']}', {
          'source_id': f.id(index),
          'journal_event_id': row['event_id'],
          'retries': 1,
          'reason': 'raw_observation_mismatch',
          'next_retry_ms': 0,
        });
      }
      tally.reset();
      routes.clear();
      sessionIssues = 0;

      final result = await upload(runtime(isRebuildBlocked: () async => false));
      expect(result['acked'], n);
      expect(sentEvents(), n);
      for (var index = 1; index <= n; index++) {
        final rows = await f.store.db.query(
          'source_journal',
          where: 'source_report_id=?',
          whereArgs: [f.id(index)],
          orderBy: 'source_revision DESC',
        );
        expect(rows, hasLength(2));
        expect(rows.first['capture_trigger'], supplementRecaptureTrigger);
        expect(rows.first['personal_save_state'], 'saved');
      }
      expect(
        tally.recaptureCandidateReads,
        1,
        reason: 'one candidate pass covers the twenty recaptures',
      );
      expect(sessionIssues, 1, reason: 'the issued session is reused');
      expect(
        routes.where((route) => route.contains('session')),
        isEmpty,
        reason: 'no extra session exchange request',
      );
      final data = await readNormalUploadBacklog(
        db: f.store.db,
        namespace: f.scope.projectNamespace,
        local: f.scope.localDatasetId,
        context: f.context,
        owner: f.scope.ownerId,
      );
      expect(data.completed, n);
      expect(data.pending, 0);
      expect(data.cannotSend, 0);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test('twenty recapture failures share one owner write', () async {
    const n = 20;
    await f.seed(n);
    for (var index = 1; index <= n; index++) {
      final row = await observeEligible(f, index);
      // A missing report row makes every recapture fail before writing any
      // new revision, so the whole pass produces failure verdicts.
      await f.personal.delete(
        'reports',
        where: 'ID=?',
        whereArgs: [f.id(index)],
      );
      await f.state.write('${f.bridge.retryPrefix}${row['event_id']}', {
        'source_id': f.id(index),
        'journal_event_id': row['event_id'],
        'retries': 1,
        'reason': 'personal_snapshot_changed',
        'next_retry_ms': 0,
      });
    }
    // The counting executor is the same boundary as the production
    // `writer.atomic` owner write permit: one call == one native grant.
    var ownerWrites = 0;
    final queue = V3SourceQueue(
      f.store.db,
      f.queue.scope,
      current: f.queue.current,
      writeExecutor: <T>(action) {
        ownerWrites++;
        return f.store.transaction(action);
      },
    );
    final bridge = NormalCaptureBridge(
      queue: queue,
      source: f.source,
      state: f.state,
      stateIn: f.state.inExecutor,
      scope: f.scope,
      context: f.context,
      sharing: f.sharing,
    );
    final issued = await resyncRawObservationMismatches(
      store: f.store,
      scope: f.scope,
      context: f.context,
      isRebuildBlocked: () async => false,
      recordOutcome: bridge.recordRecaptureOutcome,
      recordOutcomes: bridge.recordRecaptureOutcomes,
      now: f.now,
    );
    expect(issued, 0);
    // b43 budget: twenty failure verdicts must not cost twenty owner writes.
    expect(ownerWrites, lessThanOrEqualTo(10));
    expect(ownerWrites, 1, reason: 'the batch writer is one transaction');
    for (var index = 1; index <= n; index++) {
      final row = (await f.store.db.query(
        'source_journal',
        where: 'source_report_id=?',
        whereArgs: [f.id(index)],
      )).single;
      final retry = await f.state.read(
        '${f.bridge.retryPrefix}${row['event_id']}',
      );
      expect(retry, isNotNull);
      expect(retry!['recapture_attempts'], 1);
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('twenty closed unlinked holds share one owner write', () async {
    const n = 20;
    await f.seed(n);
    for (var index = 1; index <= n; index++) {
      // A control character makes the compact wire hash differ from the
      // stored journal digest, so the nine-fold evidence cannot complete.
      await f.personal.update(
        'reports',
        {'별점사유': '첫줄\n둘째줄', '별점': 4},
        where: 'ID=?',
        whereArgs: [f.id(index)],
      );
      await f.observe(index, 'body-$index', rawResult: {'C_NOW': 10});
    }
    final drain = await f.collect();
    expect(drain.inputs, hasLength(n));
    await f.send(drain, journalEvidence: (_) async => null);
    for (final row in await f.store.db.query('source_journal')) {
      final compact = compactRawEvent(row['raw_event_json'] as String)!;
      await f.store.db.update(
        'source_journal',
        {
          'raw_event_json': compact,
          'ack_status': 'stored',
          'receipt_id': 'legacy-${row['event_id']}',
          'acked_at': f.now.toIso8601String(),
        },
        where: 'event_id=?',
        whereArgs: [row['event_id']],
      );
    }

    var ownerWrites = 0;
    final queue = V3SourceQueue(
      f.store.db,
      f.queue.scope,
      current: f.queue.current,
      writeExecutor: <T>(action) {
        ownerWrites++;
        return f.store.transaction(action);
      },
    );
    final bridge = NormalCaptureBridge(
      queue: queue,
      source: f.source,
      state: f.state,
      stateIn: f.state.inExecutor,
      scope: f.scope,
      context: f.context,
      sharing: f.sharing,
    );
    await bridge.link(now: f.now);

    // b43 budget: twenty closed-link holds must not cost twenty owner writes.
    expect(ownerWrites, lessThanOrEqualTo(10));
    expect(ownerWrites, 1, reason: 'the closed-link page is one transaction');
    for (final row in await f.store.db.query('source_journal')) {
      final retry = await f.state.read(
        '${f.bridge.retryPrefix}${row['event_id']}',
      );
      expect(retry?['reason'], 'personal_snapshot_changed');
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  for (final (rows, completed, queryLimit, bodyPages, unique) in [
    (300, 80, 9, 1, false),
    (300, 300, 9, 2, false),
    (3258, 867, 53, 4, false),
    (3258, 3258, 53, 13, false),
    (3258, 3258, 53, 13, true),
  ]) {
    test('R5 panel structure $rows rows with $completed completed '
        '(${unique ? 'unique' : 'shared'} supplement)', () async {
      await seedPanelBacklog(
        f,
        rows,
        realisticCompletedCount: completed,
        uniqueSupplements: unique,
      );
      final snapshot =
          (await f.store.db.rawQuery(
                'SELECT MIN(length(CAST(raw_event_json AS BLOB))) n FROM source_journal',
              )).single['n']!
              as int;
      expect(snapshot, greaterThanOrEqualTo(6700));

      final readings = <int>[];
      late _PanelReadCost cost;
      // The wire-hash cache is now a requirement, not an optimization detail:
      // identical (text, digest) inputs must not be re-hashed on repeated panel
      // reads. setUp resets the cache, so i == 0 is cold and i > 0 is warm.
      for (var i = 0; i < 3; i++) {
        cost = _PanelReadCost();
        final previousHashProbe = NormalObservation.debugOnAlternateWireHash;
        final previousSqlProbe = tally.onPanelRead;
        NormalObservation.debugOnAlternateWireHash = () => cost.hashes++;
        tally.onPanelRead = cost.observe;
        final clock = Stopwatch()..start();
        late final NormalUploadBacklog result;
        try {
          result = await runZoned(
            () => readNormalUploadBacklog(
              db: f.store.db,
              namespace: f.scope.projectNamespace,
              local: f.scope.localDatasetId,
              context: f.context,
              owner: f.scope.ownerId,
            ),
            zoneValues: {_panelSql: true},
          );
        } finally {
          clock.stop();
          tally.onPanelRead = previousSqlProbe;
          NormalObservation.debugOnAlternateWireHash = previousHashProbe;
        }
        readings.add(clock.elapsedMilliseconds);
        expect(
          cost.bodyRows,
          completed,
          reason: 'only completed fixture bodies are fetched',
        );
        expect(
          cost.lineages,
          0,
          reason: 'current origins must not run lineage SQL',
        );
        expect(
          cost.bodyPages,
          bodyPages,
          reason: 'one body query per evidenced page',
        );
        expect(
          cost.jsonbPages,
          bodyPages,
          reason: 'one materialized JSONB parse per body page',
        );
        expect(
          cost.hashes,
          unique ? (i == 0 ? completed : 0) : (i == 0 ? 1 : 0),
          reason:
              'the alternate hash runs once per distinct supplement on the '
              'first read; identical (text, digest) inputs are reused by the '
              'process cache afterwards. Repeated reads must not re-hash; '
              'see normal_observation_wire_cache_test.dart.',
        );
        expect(
          cost.queries,
          lessThanOrEqualTo(queryLimit),
          reason: 'bounded panel query count',
        );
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
            rows,
            rows - completed,
            completed,
            completed,
            0,
            0,
            0,
            completed == rows ? null : '2026-11-20T12:00:00.000Z',
          ),
        );
      }
      final metadata = cost.metadata!;
      final plan = await f.store.db.rawQuery(
        'EXPLAIN QUERY PLAN ${metadata.sql}',
        metadata.arguments as List<Object?>,
      );
      expect(
        plan.where(
          (row) => (row['detail'] as String).contains('normal_journal_source'),
        ),
        hasLength(2),
      );

      final lastStorageClock = Stopwatch()..start();
      final last = await readV3LastStorageConfirmation(
        f.store.db,
        owner: f.scope.ownerId,
        local: f.scope.localDatasetId,
        context: f.context,
      );
      final lastStorageMs = lastStorageClock.elapsedMilliseconds;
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
        'R5 panel rows=$rows completed=$completed unique=$unique $cost '
        'backlogMs=$readings medianMs=$median lastStorageMs=$lastStorageMs '
        'minimumBodyBytes=$snapshot plan=$plan',
      );
      expect(
        median,
        lessThanOrEqualTo(5000),
        reason: 'coarse wall-clock alarm',
      );
    }, timeout: const Timeout(Duration(minutes: 2)));
  }

  test(
    'S20 legacy summary uses one disposition list and outbox-first lookups',
    () async {
      final db = f.store.db;
      final fingerprint = f.context['contributor_fingerprint']! as String;
      final scope = LegacyScope(
        owner: f.scope.ownerId,
        dataset: f.scope.datasetKey,
        local: f.scope.localDatasetId,
        fingerprint: fingerprint,
        binding: {
          'connection_id': f.context['connection_id'],
          'consent_grant_id': f.context['consent_grant_id'],
          'writer_epoch': f.context['writer_epoch'],
        },
      );
      // The non-outbox journals model history that the panel should never scan.
      await db.execute(
        '''
      WITH RECURSIVE numbers(n) AS (
        VALUES(1) UNION ALL SELECT n+1 FROM numbers WHERE n<12812
      )
      INSERT INTO source_journal(
        event_id,project_namespace,local_dataset_id,dataset_key,
        source_report_id,source_revision,event_type,captured_at,capture_trigger,
        schema_version,parser_version,payload_json,payload_sha256,eligible,
        contributor_fingerprint,personal_save_state
      )
      SELECT 'legacy-event-'||n,?,?,CASE WHEN n=7074 THEN 'other-dataset' ELSE ? END,
        'legacy-source-'||n,n,'upsert','2026-11-20T12:00:00Z','fixture',
        3,'fixture','{}','fixture',1,
        CASE WHEN n=7075 THEN 'other-fingerprint' ELSE ? END,'saved'
      FROM numbers
    ''',
        [f.scope.projectNamespace, scope.local, scope.dataset, fingerprint],
      );
      await db.execute('''
      INSERT INTO outbox(event_id,state,enqueued_trigger,enqueued_at)
      SELECT event_id,'pending','fixture','2026-11-20T12:00:00Z'
      FROM source_journal WHERE source_revision<=7075 ORDER BY source_revision
    ''');
      expect(await db.rawQuery('SELECT COUNT(*) n FROM source_journal'), [
        {'n': 12812},
      ]);
      expect(await db.rawQuery('SELECT COUNT(*) n FROM outbox'), [
        {'n': 7075},
      ]);

      Future<List<String>> explain(String sql, List<Object?> args) async =>
          (await db.rawQuery(
            'EXPLAIN QUERY PLAN $sql',
            args,
          )).map((row) => row['detail']! as String).toList();

      Future<({int unknown, String sql, List<Object?> args})>
      traceSummary() async {
        final scans = <SqfliteLoggerSqlEvent>[];
        final previous = tally.onPanelRead;
        tally.onPanelRead = (event) {
          if (event.sql.contains('FROM outbox o')) scans.add(event);
        };
        try {
          final summary = await runZoned(
            () => LegacyOutbox.summary(db, scope.stateScope),
            zoneValues: {_panelSql: true},
          );
          final query = scans.single;
          return (
            unknown: summary.unknown,
            sql: query.sql,
            args: query.arguments as List<Object?>,
          );
        } finally {
          tally.onPanelRead = previous;
        }
      }

      void expectJournalLookups(List<String> plan) {
        expect(
          plan,
          contains(startsWith('SCAN o')),
          reason: 'the outbox drives the join',
        );
        expect(
          plan,
          contains(
            matches(r'^SEARCH j USING (COVERING )?INDEX .*\(event_id=\?\)'),
          ),
          reason: 'look up only matching journal entries by event ID',
        );
        expect(
          plan,
          isNot(contains(matches(r'^SCAN (j|source_journal)\b'))),
          reason: 'no full journal scan',
        );
      }

      expect((await LegacyOutbox.summary(db, scope.stateScope)).unknown, 0);
      await f.store.setMeta(
        'v3_activation:${scope.owner}/${scope.dataset}',
        jsonEncode({'contributor_fingerprint': fingerprint}),
      );
      final uninitialized = await traceSummary();
      expect(
        uninitialized.unknown,
        7073,
        reason: 'other dataset and fingerprint are excluded',
      );
      final uninitializedPlan = await explain(
        uninitialized.sql,
        uninitialized.args,
      );
      await LegacyOutbox(
        db: db,
        scope: scope,
        current: (_) async => true,
        sqlState: (tx, stateScope) => SqlV3State(tx, stateScope),
      ).initialize();
      for (final index in await db.rawQuery(
        'PRAGMA index_list(legacy_outbox_disposition)',
      )) {
        final fields = await db.rawQuery(
          'SELECT name FROM pragma_index_info(?) ORDER BY seqno',
          [index['name']],
        );
        expect(fields.first['name'], isNot('physical_id'));
      }
      // Retained dispositions for removed outbox rows force the previous
      // correlated query to inspect all its candidates for each scoped row.
      await db.execute(
        '''
      INSERT INTO legacy_outbox_disposition(
        id,physical_id,fingerprint,scan_scope,audience,decision,version,value
      )
      SELECT 'historical-'||rowid,rowid+7075,?,?,?,'sealed',1,'{}' FROM outbox
    ''',
        [fingerprint, scope.stateScope, scope.stateScope],
      );
      expect(
        await db.rawQuery('SELECT COUNT(*) n FROM legacy_outbox_disposition'),
        [
          {'n': 7075},
        ],
      );

      final initialized = await traceSummary();
      expect(initialized.unknown, 7073);
      final afterPlan = await explain(initialized.sql, initialized.args);
      expect(
        afterPlan,
        isNot(contains(startsWith('CORRELATED SCALAR SUBQUERY'))),
        reason: 'one legacy disposition list, no correlated disposition scan',
      );
      expect(afterPlan, contains(startsWith('LIST SUBQUERY')));
      expectJournalLookups(afterPlan);
      expectJournalLookups(uninitializedPlan);
      expect(uninitializedPlan, isNot(contains(startsWith('LIST SUBQUERY'))));

      const previousSql =
          'SELECT COUNT(*) n FROM outbox o JOIN source_journal j ON j.event_id=o.event_id '
          'WHERE j.dataset_key=? AND j.contributor_fingerprint IS ? '
          'AND NOT EXISTS(SELECT 1 FROM legacy_outbox_disposition d WHERE d.physical_id=o.rowid)';
      final beforePlan = await explain(previousSql, initialized.args);
      Future<List<double>> measureQueries(String sql) async {
        final samples = <double>[];
        for (var i = 0; i < 3; i++) {
          final watch = Stopwatch()..start();
          final count = await db.rawQuery(sql, initialized.args);
          watch.stop();
          expect(count.single['n'], 7073);
          samples.add(watch.elapsedMicroseconds / 1000);
        }
        return samples;
      }

      final previousTimes = await measureQueries(previousSql);
      final currentTimes = await measureQueries(initialized.sql);
      double median(List<double> samples) => (samples.toList()..sort())[1];
      // ignore: avoid_print
      print(
        'R5 legacy previousMs=$previousTimes medianMs=${median(previousTimes)} '
        'currentMs=$currentTimes medianMs=${median(currentTimes)} '
        'previousPlan=$beforePlan currentPlan=$afterPlan uninitializedPlan=$uninitializedPlan',
      );

      await db.execute(
        'UPDATE legacy_outbox_disposition SET physical_id=physical_id-7075',
      );
      expect((await LegacyOutbox.summary(db, scope.stateScope)).unknown, 0);
      await db.execute(
        'DELETE FROM legacy_outbox_disposition WHERE physical_id IN (1,2,7074,7075)',
      );
      expect(
        (await LegacyOutbox.summary(db, scope.stateScope)).unknown,
        2,
        reason: 'only the two in-scope holes are counted',
      );
      // A second disposition for a physical row must not inflate the count.
      await db.execute(
        '''
      INSERT INTO legacy_outbox_disposition(
        id,physical_id,fingerprint,scan_scope,audience,decision,version,value
      ) VALUES('duplicate',3,?,?,'other-audience','sealed',1,'{}')
    ''',
        [fingerprint, scope.stateScope],
      );
      final summary = await LegacyOutbox.summary(db, scope.stateScope);
      expect((summary.unknown, summary.sealed), (2, 7071));
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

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

      // The call-site table is an exact decomposition, not a sample: the sum
      // of every site's count must equal the measured whole at both N.
      for (final n in [1, 5]) {
        final sites = siteMeasured[mode]![n]!;
        final whole = measured[mode]![n]!;
        for (final kind in ['permits', 'writeTx', 'readTx']) {
          final sum = sites.values.fold<int>(0, (v, s) => v + (s[kind] ?? 0));
          expect(
            sum,
            whole[kind],
            reason:
                '$mode n=$n $kind: every call site is attributed exactly once '
                '($sites)',
          );
        }
      }
      final sa = siteMeasured[mode]![1]!, sb = siteMeasured[mode]![5]!;
      final labels = <String>{...sa.keys, ...sb.keys}.toList()..sort();
      int at(Map<String, Map<String, int>> s, String site, String kind) =>
          s[site]?[kind] ?? 0;
      String perReport(num value) => value.toStringAsFixed(2);
      final rows = <String>[
        '[SITES] $mode per-report slope = (N=5 - N=1)/4',
        '  ${'call site'.padRight(28)} permits  writeTx  readTx',
        for (final site in labels)
          '  ${site.padRight(28)} '
              '${perReport((at(sb, site, 'permits') - at(sa, site, 'permits')) / 4)}'
              '     '
              '${perReport((at(sb, site, 'writeTx') - at(sa, site, 'writeTx')) / 4)}'
              '     '
              '${perReport((at(sb, site, 'readTx') - at(sa, site, 'readTx')) / 4)}',
      ];
      // ignore: avoid_print
      print(rows.join('\n'));
    });
  }
}
