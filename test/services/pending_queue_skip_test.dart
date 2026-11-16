// N3-QUEUESKIP: synthetic API responses with real SQLite, capture, queue and ACK paths.
import 'dart:async';
import 'dart:io';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:flutter_test/flutter_test.dart';
// Test-only adapter from the existing path_provider dependency.
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:safetyreport/community/capture/capture_retry_store.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/community/v3/normal_observation.dart'
    show normalContributor;
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/official_api_error.dart';
import 'package:safetyreport/services/network_request_exception.dart';
import 'package:safetyreport/services/prefs_inbox.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:safetyreport/services/standalone_auto_sync_service.dart';
import 'package:safetyreport/services/standalone_pending_queue_store.dart';
import 'package:safetyreport/services/maintenance_service.dart'
    show PhotoBackfillResult;
import 'package:safetyreport/services/sync_engine.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import '../support/capture_judge.dart';

const _channel = MethodChannel('com.fentanest.mysafetyreport/permissions');

class _TempPaths extends PathProviderPlatform {
  _TempPaths(this.path);
  final String path;
  @override
  Future<String?> getApplicationDocumentsPath() async => path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
}

class _NoNetwork extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      throw StateError('Network forbidden by fixture');
}

Map<String, dynamic> _detail(
  String id,
  String number, {
  bool answered = true,
}) => {
  'C_NO': id,
  'STTEMNT_NO': number,
  'C_NOW': answered ? 10 : 3,
  'C_A_TITLE': '(자동차·교통위반) 신호위반',
  'C_DATE': '2026-09-22 08:00:00',
  'C_A_CONTENTS': '본 신고는 안전신문고 앱의 자동차·교통위반 메뉴로 접수된 신고입니다\n합성 신고',
  'STSFDG_SCORE': 0,
  'answers': answered
      ? [
          {
            'C_MANAGER_TYPE_NM': '수용',
            'C_MANAGE_CONTENTS': '합성 답변',
            'C_MANAGE_ORG_NAME': '시험기관',
            'C_DATE': '2026-11-08',
          },
        ]
      : [],
};

const _old = (id: 'OLD00001', number: 'SPP-2609-2206517');
const _mine = (id: 'MINE0001', number: 'SPP-2609-2251571');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late CommunityStore store;
  late PathProviderPlatform originalPaths;
  late HttpOverrides? originalHttp;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('sr_queueskip_');
    originalPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TempPaths(dir.path);
    await LocalDbService.closeDb();
    await databaseFactory.setDatabasesPath(dir.path);
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope', 
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    SyncEngine.projectNamespaceForTest = 'fold209';
    SyncEngine.openCommunityStoreForTest = () async => store;
    SyncEngine.retryFileForTest = File('${dir.path}/retry.json');
    SyncEngine.backfillForTest = () async => const PhotoBackfillResult();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async => null);
    originalHttp = HttpOverrides.current;
    HttpOverrides.global = _NoNetwork();
    StandaloneAutoSyncService.forgetOutcomes([_old.number, _mine.number]);
  });
  tearDown(() async {
    HttpOverrides.global = originalHttp;
    PathProviderPlatform.instance = originalPaths;
    PrefsInbox.useNativeBridgeForTest = false;
    StandaloneApiService.detailForTest = null;
    StandaloneApiService.listForTest = null;
    SyncEngine.projectNamespaceForTest = null;
    SyncEngine.openCommunityStoreForTest = null;
    SyncEngine.retryFileForTest = null;
    SyncEngine.backfillForTest = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });

  Future<void> seed(({String id, String number}) r) =>
      SyncEngine.captureAndSaveDetail(
        cNo: r.id,
        item: {},
        detail: _detail(r.id, r.number, answered: false),
        trigger: 'realtime',
        tracker: CaptureTracker(),
        communityStore: store,
        retryFile: SyncEngine.retryFileForTest!,
        projectNamespace: 'fold209',
      );

  Future<List<String>> queue() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    return StandalonePendingQueueStore.read(prefs);
  }

  Future<String> statusOf(String number) async =>
      (await LocalDbService.getReportByNumber(number))!.status;

  Future<void> enqueue(List<({String id, String number})> reports) async {
    for (final r in reports) {
      await seed(r);
    }
    await StandalonePendingQueueStore.append(reports.map((r) => r.number));
  }

  Future<SingleSyncSummary> run({
    Set<String> prefer = const {},
    bool backgroundWorker = true,
    SharingStatusService? sharing,
  }) async {
    final drain = StandaloneAutoSyncService.drainIfPending(
      backgroundWorker: backgroundWorker,
      prefer: prefer,
      // Merge: a real service when the caller gives one, otherwise the
      // backfill side's explicit personal-only judgment.
      sharing: sharing ?? personalOnlyInTest,
    );
    final summary = await StandaloneAutoSyncService.waitForOutcomes([
      _old.number,
    ], drain);
    await drain;
    return summary;
  }

  for (final status in [401, 403, 429, 503]) {
    test(
      'HTTP display pending $status retains classification and hides diagnostic data',
      () async {
        await enqueue([_old, _mine]);
        final logs = <String>[];
        final sub = SyncEngine.events.listen((e) => logs.add(e.message));
        addTearDown(sub.cancel);
        final fetched = <String>[];
        StandaloneApiService.detailForTest = (id) async {
          fetched.add(id);
          if (id == _old.id) {
            throw OfficialApiException(
              operation: OfficialApiOperation.detail,
              httpStatus: status,
              appCode: 'private_token_do_not_display',
            );
          }
          final d = _detail(_mine.id, _mine.number);
          return (result: d, envelope: {'result': d});
        };
        final summary = await run();
        await Future<void>.delayed(Duration.zero);
        expect(summary.message, endsWith('($status)'));
        expect(logs.any((l) => l.endsWith('($status)')), isTrue);
        expect(logs.join('\n'), isNot(contains('OfficialApiException')));
        expect(logs.join('\n'), isNot(contains('private_token')));
        final login = status == 401;
        expect(fetched, login ? [_old.id] : [_old.id, _mine.id]);
        expect(
          await queue(),
          login ? [_old.number, _mine.number] : [_old.number],
        );
      },
    );
  }

  for (final error in [
    const OfficialSessionRejectedException(httpStatus: 401),
    const OfficialSessionRejectedException(httpStatus: 403),
    const OfficialRateLimitedException(httpStatus: 429),
    const OfficialNetworkException(httpStatus: 503),
    const SocketException('https://secret-host/token'),
    TimeoutException('https://secret-host/token'),
  ]) {
    test(
      'HTTP display typed pending $error still stops with connection outcome',
      () async {
        await enqueue([_old, _mine]);
        final logs = <String>[];
        final sub = SyncEngine.events.listen((e) => logs.add(e.message));
        addTearDown(sub.cancel);
        var calls = 0;
        StandaloneApiService.detailForTest = (_) async {
          calls++;
          throw error;
        };
        final summary = await run();
        await Future<void>.delayed(Duration.zero);
        expect(calls, 1);
        expect(await queue(), [_old.number, _mine.number]);
        expect(summary.message, contains('연결하지 못했어요'));
        if (error is AuthTemporarilyUnavailableException) {
          expect(summary.message, endsWith('(${error.httpStatus})'));
        } else {
          expect(summary.message, isNot(matches(r'\(\d{3}\)$')));
        }
        expect(logs.join('\n'), isNot(contains('secret-host')));
      },
    );
  }

  test(
    'HTTP display pending list fallback keeps its outcome but shows the response code',
    () async {
      await seed(_mine);
      await StandalonePendingQueueStore.append([_old.number, _mine.number]);
      StandaloneApiService.listForTest = (_, _) async =>
          throw const OfficialApiException(
            operation: OfficialApiOperation.list,
            httpStatus: 503,
          );
      final fetched = <String>[];
      StandaloneApiService.detailForTest = (id) async {
        fetched.add(id);
        throw StateError('must not fetch');
      };
      final summary = await run();
      expect(summary.message, contains('이번에는 고른 신고를 확인하지 못했어요'));
      expect(summary.message, endsWith('(503)'));
      expect(fetched, isEmpty);
      expect(await queue(), [_old.number, _mine.number]);
    },
  );

  for (final preferred in [false, true]) {
    test(
      'N6 three portal 403s stop with login advice and preserve every item (preferred=$preferred)',
      () async {
        final reports = [
          _old,
          _mine,
          (id: 'THIRD001', number: 'SPP-2609-2251572'),
          (id: 'FOURTH01', number: 'SPP-2609-2251573'),
        ];
        await enqueue(reports);
        final fetched = <String>[];
        final logs = <String>[];
        final sub = SyncEngine.events.listen((e) => logs.add(e.message));
        addTearDown(sub.cancel);
        StandaloneApiService.detailForTest = (id) async {
          fetched.add(id);
          throw const OfficialApiException(
            operation: OfficialApiOperation.detail,
            httpStatus: 403,
          );
        };
        StandaloneAutoSyncService.forgetOutcomes(reports.map((r) => r.number));
        final drain = StandaloneAutoSyncService.drainIfPending(
          sharing: personalOnlyInTest,
          backgroundWorker: true,
          prefer: preferred ? reports.map((r) => r.number).toSet() : {},
        );
        final liveSummary = await StandaloneAutoSyncService.waitForOutcomes(
          reports.take(3).map((r) => r.number).toList(),
          drain,
        );
        await drain;
        expect(liveSummary.message, contains('다시 로그인해야 해요'));
        expect(liveSummary.message, endsWith('(403)'));
        await Future<void>.delayed(Duration.zero);
        final summary = await StandaloneAutoSyncService.waitForOutcomes(
          reports.take(3).map((r) => r.number).toList(),
          StandaloneAutoSyncService.idle,
        );
        expect(fetched, reports.take(3).map((r) => r.id).toList());
        expect(await queue(), reports.map((r) => r.number).toList());
        expect(
          logs.any((l) => l.contains('로그인') && l.endsWith('(403)')),
          isTrue,
        );
        expect(summary.message, contains('다시 로그인해야 해요'));
        expect(summary.message, endsWith('(403)'));
      },
    );
  }

  test(
    'N6 a mixed failure streak keeps the three-item cap without login advice',
    () async {
      final reports = [
        _old,
        _mine,
        (id: 'THIRD001', number: 'SPP-2609-2251572'),
        (id: 'FOURTH01', number: 'SPP-2609-2251573'),
      ];
      await enqueue(reports);
      final fetched = <String>[];
      final logs = <String>[];
      final sub = SyncEngine.events.listen((e) => logs.add(e.message));
      addTearDown(sub.cancel);
      StandaloneApiService.detailForTest = (id) async {
        fetched.add(id);
        throw OfficialApiException(
          operation: OfficialApiOperation.detail,
          httpStatus: id == _mine.id ? 500 : 403,
        );
      };
      await run();
      await Future<void>.delayed(Duration.zero);
      expect(fetched, reports.take(3).map((r) => r.id).toList());
      expect(await queue(), reports.map((r) => r.number).toList());
      expect(logs.any((l) => l.contains('로그인')), isFalse);
    },
  );

  test('N6 a successful save resets the portal 403 streak', () async {
    final reports = [
      for (var i = 0; i < 6; i++)
        (id: 'REPORT0$i', number: 'SPP-2609-225158$i'),
    ];
    await enqueue(reports);
    final fetched = <String>[];
    StandaloneApiService.detailForTest = (id) async {
      fetched.add(id);
      final index = reports.indexWhere((r) => r.id == id);
      if (index != 2 && index != 5) {
        throw const OfficialApiException(
          operation: OfficialApiOperation.detail,
          httpStatus: 403,
        );
      }
      final d = _detail(id, reports[index].number);
      return (result: d, envelope: {'result': d});
    };
    await run();
    expect(fetched, reports.map((r) => r.id).toList());
    expect(await queue(), [
      for (var i in [0, 1, 3, 4]) reports[i].number,
    ]);
  });

  for (final native in [false, true]) {
    test(
      'notFound skips to the next report, retaining the missing report (native=$native)',
      () async {
        await seed(_mine);
        final records = <Map<String, String>>[
          {
            'key': '${PrefsInbox.queue}native.skip.001.old',
            'value': _old.number,
          },
          {
            'key': '${PrefsInbox.queue}native.skip.002.mine',
            'value': _mine.number,
          },
        ];
        final acknowledged = <String>[];
        if (native) {
          PrefsInbox.useNativeBridgeForTest = true;
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(_channel, (call) async {
                if (call.method == 'processingInboxRead') {
                  return {
                    'pending': List.of(records),
                    'acknowledged': <String>[],
                    'migrated': <String>[],
                  };
                }
                if (call.method == 'processingInboxAck') {
                  final keys = ((call.arguments as Map)['keys'] as List)
                      .cast<String>();
                  acknowledged.addAll(keys);
                  records.removeWhere((r) => keys.contains(r['key']));
                  return true;
                }
                return null;
              });
        } else {
          await StandalonePendingQueueStore.append([_old.number, _mine.number]);
        }
        var lists = 0;
        StandaloneApiService.listForTest = (_, _) async {
          lists++;
          return {'totalCnt': 0, 'result': <dynamic>[]};
        };
        final fetched = <String>[];
        StandaloneApiService.detailForTest = (id) async {
          fetched.add(id);
          final d = _detail(_mine.id, _mine.number);
          return (result: d, envelope: {'result': d});
        };
        final summary = await run();
        expect(fetched, [_mine.id]);
        expect(lists, 1);
        expect(await queue(), [_old.number]);
        expect(summary.problem, isTrue);
        expect(summary.message, contains('목록에서 이 신고를 찾지 못했어요'));
        if (native) {
          expect(records.map((r) => r['value']), [_old.number]);
          expect(acknowledged, ['${PrefsInbox.queue}native.skip.002.mine']);
        }
      },
    );
  }

  for (final failure in [
    (
      'HTTP 500',
      const OfficialApiException(
        operation: OfficialApiOperation.detail,
        httpStatus: 500,
      ),
    ),
    for (final word in ['네트워크', 'errno', 'reset', 'timed out'])
      ('non-network detail mentioning $word', FormatException(word)),
    ('parse error', const FormatException('synthetic malformed detail')),
    ('DetailFailed', DetailFailed('synthetic one-report save failure')),
  ]) {
    test('${failure.$1} skips once and is retried in the next drain', () async {
      await enqueue([_old, _mine]);
      final fetched = <String>[];
      StandaloneApiService.detailForTest = (id) async {
        fetched.add(id);
        if (id == _old.id) throw failure.$2;
        final d = _detail(_mine.id, _mine.number);
        return (result: d, envelope: {'result': d});
      };
      final summary = await run();
      expect(fetched, [_old.id, _mine.id]);
      expect(await queue(), [_old.number]);
      expect(summary.problem, isTrue);
      expect(summary.message, contains('확인하는 중에 문제가 생겼어요'));
      await run();
      expect(fetched, [_old.id, _mine.id, _old.id]);
      expect(await queue(), [_old.number]);
    });
  }

  test(
    'a real capture failure becomes DetailFailed and the next report is saved',
    () async {
      await enqueue([_old, _mine]);
      const owner = '33333333-3333-4333-8333-333333333333';
      const grant = '66666666-6666-4666-8666-666666666666';
      const connection = '55555555-5555-4555-8555-555555555555';
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('sharing_selected_v1', true);
      await store.setMeta('db_incarnation', 'queue-capture-db');
      await store.setContext({
        'dataset_key': 'a' * 64,
        'contributor_fingerprint': normalContributor(owner),
        'consent_grant_id': grant,
        'connection_id': connection,
        'writer_epoch': 7,
      });
      await store.setMeta(
        localCaptureOriginMetaKey,
        jsonEncode({
          'owner_id': owner,
          'dataset_key': 'a' * 64,
          'contributor_fingerprint': normalContributor(owner),
          'grant_id': grant,
          'connection_id': connection,
          'writer_epoch': 7,
          'local_dataset_id': await store.localDatasetId(),
          'db_incarnation': 'queue-capture-db',
          'revocation_revision': 0,
        }),
      );
      final sharing = SharingStatusService(
        store: store,
        serverCheck: () async => throw StateError('capture must stay local'),
      );
      final before = await statusOf(_old.number);
      await store.db.execute("""
      CREATE TRIGGER reject_one_capture BEFORE INSERT ON source_journal
      WHEN NEW.source_report_id = 'OLD00001'
      BEGIN SELECT RAISE(ABORT, 'synthetic one-report capture failure'); END
    """);
      final fetched = <String>[];
      StandaloneApiService.detailForTest = (id) async {
        fetched.add(id);
        final r = id == _old.id ? _old : _mine;
        final d = _detail(r.id, r.number);
        return (result: d, envelope: {'result': d});
      };
      final summary = await run(sharing: sharing);
      expect(fetched, [_old.id, _mine.id]);
      expect(await queue(), [_old.number]);
      expect(await statusOf(_old.number), before);
      expect(await statusOf(_mine.number), isNot(before));
      expect(summary.message, contains('확인하는 중에 문제가 생겼어요'));
    },
  );

  for (final failure in [
    ('connection', const SocketException('synthetic offline'), '연결하지 못했어요'),
    ('socket errno', const SocketException('errno = 104'), '연결하지 못했어요'),
    ('socket reset', const SocketException('Connection reset'), '연결하지 못했어요'),
    ('timeout', TimeoutException('timed out'), '연결하지 못했어요'),
    ('http client', http.ClientException('reset'), '연결하지 못했어요'),
    ('TLS handshake', const HandshakeException('reset'), '연결하지 못했어요'),
    ('TLS', const TlsException('errno'), '연결하지 못했어요'),
    ('official retry exhausted', const OfficialNetworkException(), '연결하지 못했어요'),
    (
      'server retry exhausted without network words',
      const NetworkRequestException('다시 시도해 주세요.', cause: null),
      '연결하지 못했어요',
    ),
    ('login', const TokenExpiredException(), '다시 로그인해야 해요'),
    for (final status in [401, 419])
      (
        'portal HTTP $status',
        OfficialApiException(
          operation: OfficialApiOperation.detail,
          httpStatus: status,
        ),
        '다시 로그인해야 해요',
      ),
    (
      'auth transient',
      const AuthTemporarilyUnavailableException('synthetic'),
      '연결하지 못했어요',
    ),
    ('429 exhausted', const OfficialRateLimitedException(), '연결하지 못했어요'),
  ]) {
    test('${failure.$1} stops without trying the following report', () async {
      await enqueue([_old, _mine]);
      final fetched = <String>[];
      StandaloneApiService.detailForTest = (id) async {
        fetched.add(id);
        throw failure.$2;
      };
      final summary = await run();
      expect(fetched, [_old.id]);
      expect(await queue(), [_old.number, _mine.number]);
      expect(summary.message, contains(failure.$3));
    });
  }

  test(
    'CaptureStoreUnavailable stops without trying the following report',
    () async {
      await enqueue([_old, _mine]);
      await SyncEngine.retryFileForTest!.writeAsString('{not a list');
      final fetched = <String>[];
      StandaloneApiService.detailForTest = (id) async {
        fetched.add(id);
        final d = _detail(_old.id, _old.number);
        return (result: d, envelope: {'result': d});
      };
      final summary = await run();
      expect(fetched, [_old.id]);
      expect(await queue(), [_old.number, _mine.number]);
      expect(summary.message, contains('휴대폰에 저장하지 못했어요'));
    },
  );

  for (final preferred in [false, true]) {
    test(
      'three consecutive item failures stop before a fourth request (preferred=$preferred)',
      () async {
        final reports = [
          _old,
          _mine,
          (id: 'THIRD001', number: 'SPP-2609-2251572'),
          (id: 'FOURTH01', number: 'SPP-2609-2251573'),
        ];
        await enqueue(reports);
        final fetched = <String>[];
        StandaloneApiService.detailForTest = (id) async {
          fetched.add(id);
          throw const FormatException('synthetic outage');
        };
        final prefer = preferred
            ? reports.map((r) => r.number).toSet()
            : <String>{};
        await run(prefer: prefer);
        expect(fetched, reports.take(3).map((r) => r.id).toList());
        expect(await queue(), reports.map((r) => r.number).toList());
        if (preferred) {
          final summary = await StandaloneAutoSyncService.waitForOutcomes([
            reports.last.number,
          ], StandaloneAutoSyncService.idle);
          expect(summary.handedOver, isFalse);
          expect(summary.message, contains('이번에는 고른 신고를 확인하지 못했어요'));
        }
      },
    );
  }

  test('notFound and other share the consecutive failure limit', () async {
    final reports = [
      _old,
      _mine,
      (id: 'THIRD001', number: 'SPP-2609-2251572'),
      (id: 'FOURTH01', number: 'SPP-2609-2251573'),
    ];
    for (final r in reports.skip(1)) {
      await seed(r);
    }
    await StandalonePendingQueueStore.append(reports.map((r) => r.number));
    StandaloneApiService.listForTest = (_, _) async => {
      'totalCnt': 0,
      'result': <dynamic>[],
    };
    final fetched = <String>[];
    StandaloneApiService.detailForTest = (id) async {
      fetched.add(id);
      throw const FormatException('synthetic outage');
    };
    await run();
    expect(fetched, reports.skip(1).take(2).map((r) => r.id).toList());
    expect(await queue(), reports.map((r) => r.number).toList());
  });

  test('a success resets the consecutive failure count', () async {
    final reports = [
      for (var i = 0; i < 6; i++)
        (id: 'REPORT0$i', number: 'SPP-2609-225158$i'),
    ];
    await enqueue(reports);
    final fetched = <String>[];
    StandaloneApiService.detailForTest = (id) async {
      fetched.add(id);
      final r = reports.firstWhere((r) => r.id == id);
      if (r != reports[2] && r != reports[5]) {
        throw const FormatException('synthetic one-report failure');
      }
      final d = _detail(r.id, r.number);
      return (result: d, envelope: {'result': d});
    };
    await run();
    expect(fetched, reports.map((r) => r.id).toList());
    expect(await queue(), [
      for (var i in [0, 1, 3, 4]) reports[i].number,
    ]);
  });

  test(
    'new events for an attempted number survive until the next drain',
    () async {
      await enqueue([_old, _mine]);
      final fetched = <String>[];
      StandaloneApiService.detailForTest = (id) async {
        fetched.add(id);
        final r = id == _old.id ? _old : _mine;
        if (id == _old.id && fetched.length == 1) {
          await StandalonePendingQueueStore.append([_old.number]);
        }
        final d = _detail(r.id, r.number);
        return (result: d, envelope: {'result': d});
      };
      await run();
      expect(fetched, [_old.id, _mine.id]);
      expect(await queue(), [_old.number]);
    },
  );

  for (final stop in ['user', 'ownership']) {
    test('$stop stop after an item failure prevents the next fetch', () async {
      await enqueue([_old, _mine]);
      final fetched = <String>[];
      StandaloneApiService.detailForTest = (id) async {
        fetched.add(id);
        if (stop == 'user') {
          SyncEngine.stop();
        } else {
          await SyncOperationAdmission.cancelAll(store);
        }
        throw const FormatException('synthetic cancelled detail');
      };
      final summary = await run(prefer: {_old.number}, backgroundWorker: false);
      expect(fetched, [_old.id]);
      expect(await queue(), [_old.number, _mine.number]);
      expect(summary.problem, isFalse);
      expect(summary.message, contains('동기화를 멈춰서'));
    });
  }

  for (final incomplete in [false, true]) {
    test(
      'failed or incomplete list stops without skipping (incomplete=$incomplete)',
      () async {
        await seed(_mine);
        await StandalonePendingQueueStore.append([_old.number, _mine.number]);
        StandaloneApiService.listForTest = (_, _) async {
          if (!incomplete) {
            throw const SocketException('synthetic list failure');
          }
          return {'totalCnt': 1, 'result': <dynamic>[]};
        };
        final fetched = <String>[];
        StandaloneApiService.detailForTest = (id) async {
          fetched.add(id);
          throw StateError('must not fetch');
        };
        await run();
        expect(fetched, isEmpty);
        expect(await queue(), [_old.number, _mine.number]);
      },
    );
  }
}
