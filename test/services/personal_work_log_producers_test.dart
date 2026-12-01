import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/main.dart' show startForegroundSharingWork;
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/community_auth_link_channel.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/rating_service.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:safetyreport/services/work_log.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import '../support/capture_judge.dart';

const _owner = '11111111-1111-4111-8111-111111111111';
const _execution = '44444444-4444-4444-8444-444444444444:1';
const _writerKey = 'community_connection_v1';
const _failureKey = 'work_log_writer_failure';

class _UnreadableStorage extends FlutterSecureStorage {
  const _UnreadableStorage(this.unreadableKey);

  final String unreadableKey;

  @override
  Future<String?> read({
    required String key,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WindowsOptions? wOptions,
    WebOptions? webOptions,
    AppleOptions? iOptions,
    AppleOptions? mOptions,
  }) async {
    if (key == unreadableKey) throw StateError('synthetic secure read failure');
    return null;
  }
}

class _PrefsReadFailure extends InMemorySharedPreferencesStore {
  _PrefsReadFailure()
    : super.withData({
        'flutter.${AppPrefsKeys.secureStorageV11Initialized}': true,
      });
  bool failNextRead = false;

  @override
  Future<Map<String, Object>> getAll() {
    if (failNextRead) {
      failNextRead = false;
      throw StateError('synthetic prefs read failure');
    }
    return super.getAll();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <MethodCall>[];
  final originalAuth = CommunityAuthService.instance;
  final originalPrefs = SharedPreferencesStorePlatform.instance;

  setUp(() {
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.secureStorageV11Initialized: true,
    });
    FlutterSecureStorage.setMockInitialValues({});
    WorkLog.enabledForTest = true;
    calls.clear();
    messenger.setMockMethodCallHandler(WorkLog.channel, (call) async {
      calls.add(call);
      if (call.method != 'workLogBegin') return null;
      return {
        'execution_id': _execution,
        'wire_run_id': '33333333-3333-4333-8333-333333333333',
        'correlation_run_id': null,
        'stream_epoch': '55555555-5555-4555-8555-555555555555',
        'start_seq': 1,
      };
    });
  });

  tearDown(() {
    WorkLog.resetDiagnosticsForTest();
    WorkLog.enabledForTest = null;
    CommunityAuthService.instance = originalAuth;
    SharedPreferencesStorePlatform.instance = originalPrefs;
    SyncEngine.readSharingStartupBlock = null;
    messenger.setMockMethodCallHandler(WorkLog.channel, null);
    messenger.setMockMethodCallHandler(CommunityAuthLinkChannel.channel, null);
    CommunityAuthLinkChannel.channel.setMethodCallHandler(null);
  });

  Future<void> rateOnce() async {
    final result = await RatingService.submit(
      appMode: AppMode.standalone,
      selectedReports: [
        Report.fromJson({'ID': '1', '신고번호': 'synthetic'}),
      ],
      score: 5,
      isStandaloneDemo: true,
    );
    expect(result.failureCount, 1);
    expect(result.successCount, 0);
  }

  Future<void> expectWriterFailure() async {
    expect(calls, isEmpty);
    final prefs = await SharedPreferences.getInstance();
    expect(
      jsonDecode(prefs.getString(_failureKey)!),
      containsPair('code', 'work_log_unavailable'),
    );
  }

  void expectRun(
    String category,
    String stage,
    String result,
    WorkCounts counts, {
    String? owner,
    String loginEpoch = 'unbound',
  }) {
    expect(calls.map((call) => call.method), ['workLogBegin', 'workLogFinish']);
    expect(calls.first.arguments, {
      'local_api_version': 2,
      'owner_user_id': owner,
      'login_epoch': loginEpoch,
      'correlation_run_id': null,
      'category': category,
      'stage': stage,
    });
    expect(calls.last.arguments, {
      'local_api_version': 2,
      'execution_id': _execution,
      'result_code': result,
      'counts': counts.toJson(),
    });
    calls.clear();
  }

  test(
    'personal rating returns its batch and preserves validation errors',
    () async {
      await rateOnce();
      await expectLater(
        RatingService.submit(
          appMode: AppMode.standalone,
          selectedReports: [],
          score: 5,
          cause: 'a' * (RatingService.ratingCauseMax + 1),
          isStandaloneDemo: false,
        ),
        throwsArgumentError,
      );
      expect(calls, isEmpty);
      expect((await SharedPreferences.getInstance()).get(_failureKey), isNull);
    },
  );

  test(
    'personal sync and bootstrap preserve the original body exception',
    () async {
      final error = StateError('synthetic body failure');
      SyncEngine.readSharingStartupBlock = () => throw error;
      await expectLater(
        SyncEngine.start(sharing: personalOnlyInTest),
        throwsA(same(error)),
      );
      await expectLater(
        startForegroundSharingWork(
          onAuthLink: (_) async {},
          startSharingWork: () async => throw error,
        ),
        throwsA(same(error)),
      );
      expect(calls, isEmpty);
    },
  );

  test(
    'personal bootstrap registers auth and initializes diagnostics',
    () async {
      WorkLog.diagnosticsScheduling.value = const DiagnosticsSchedulingStatus(
        DiagnosticsSchedulingState.failed,
        'synthetic',
      );
      final reads = <String>[];
      final links = <String>[];
      messenger.setMockMethodCallHandler(CommunityAuthLinkChannel.channel, (
        call,
      ) async {
        reads.add(call.method);
        return call.method == 'takePendingLink' ? 'synthetic-callback' : null;
      });

      var starts = 0;
      await startForegroundSharingWork(
        onAuthLink: (link) async {
          links.add(link);
        },
        startSharingWork: () async {
          expect(
            WorkLog.diagnosticsScheduling.value.state,
            DiagnosticsSchedulingState.unbound,
          );
          starts++;
        },
      );
      await pumpEventQueue();
      expect(starts, 1);
      expect(reads, ['takePendingLink', 'getInitialLink']);
      expect(links, ['synthetic-callback']);
      final channel = CommunityAuthLinkChannel.channel;
      await messenger.handlePlatformMessage(
        channel.name,
        channel.codec.encodeMethodCall(const MethodCall('onCommunityAuthLink')),
        null,
      );
      expect(reads.last, 'takePendingLink');
      expect(links, ['synthetic-callback', 'synthetic-callback']);
      expect(calls, isEmpty);
      expect((await SharedPreferences.getInstance()).get(_failureKey), isNull);
    },
  );

  for (final connectedAt in [null, '2026-11-01T09:10:11+09:00']) {
    test(
      'bound producers keep the diagnostic contract ($connectedAt)',
      () async {
        FlutterSecureStorage.setMockInitialValues({
          CommunityAuthService.sessionKey: jsonEncode({
            'v': 1,
            'user_id': _owner,
            'connected_at': connectedAt,
          }),
        });
        final timestamp = connectedAt == null
            ? 'legacy'
            : DateTime.parse(connectedAt).toUtc().toIso8601String();
        final epoch = sha256
            .convert(utf8.encode('$_owner|$timestamp'))
            .toString();

        SyncEngine.readSharingStartupBlock = () =>
            SyncSharingStartupBlock.waiting;
        final sync = await SyncEngine.start(sharing: personalOnlyInTest);
        expect(sync.sharingStartupBlock, SyncSharingStartupBlock.waiting);
        expectRun(
          'sync',
          'prepare_raw',
          'request_failed',
          const WorkCounts(),
          owner: _owner,
          loginEpoch: epoch,
        );
        await rateOnce();
        expectRun(
          'rating',
          'upload',
          'request_failed',
          const WorkCounts(attempted: 1, failed: 1),
          owner: _owner,
          loginEpoch: epoch,
        );

        var starts = 0;
        await startForegroundSharingWork(
          onAuthLink: (_) async {},
          startSharingWork: () async {
            starts++;
          },
        );
        expect(starts, 1);
        expectRun(
          'bootstrap',
          'bootstrap',
          'completed',
          const WorkCounts(attempted: 1, succeeded: 1),
          owner: _owner,
          loginEpoch: epoch,
        );
      },
    );
  }

  for (final evidence in <String, Object>{
    AppPrefsKeys.sharingSelected: true,
    AppPrefsKeys.sharingHadValidConsent: true,
    'community_processing_identity_v1': '{}',
  }.entries) {
    test(
      'reload observes ${evidence.key} and keeps transition tracking',
      () async {
        final cached = await SharedPreferences.getInstance();
        await SharedPreferencesStorePlatform.instance.setValue(
          evidence.value is bool ? 'Bool' : 'String',
          'flutter.${evidence.key}',
          evidence.value,
        );
        expect(cached.get(evidence.key), isNull);
        await rateOnce();
        expectRun(
          'rating',
          'upload',
          'request_failed',
          const WorkCounts(attempted: 1, failed: 1),
        );
      },
    );
  }

  for (final evidence in <String, String>{
    CommunityAuthService.pendingLoginKey: jsonEncode({
      'v': 1,
      'attempt_id': 'synthetic-login',
      'verifier': 'a' * 43,
      'started_at': DateTime.now().millisecondsSinceEpoch,
    }),
    _writerKey: jsonEncode({
      'connection_id': 'synthetic-connection',
      'dataset_key': 'synthetic-dataset',
      'writer_epoch': 1,
    }),
  }.entries) {
    test('${evidence.key} keeps unbound transition tracking', () async {
      FlutterSecureStorage.setMockInitialValues({evidence.key: evidence.value});
      await rateOnce();
      expectRun(
        'rating',
        'upload',
        'request_failed',
        const WorkCounts(attempted: 1, failed: 1),
      );
    });
  }

  for (final key in [
    CommunityAuthService.sessionKey,
    CommunityAuthService.pendingLoginKey,
    _writerKey,
  ]) {
    test(
      'malformed $key records a writer failure and preserves rating',
      () async {
        FlutterSecureStorage.setMockInitialValues({key: '{'});
        await rateOnce();
        await expectWriterFailure();
      },
    );

    test(
      'unreadable $key records a writer failure and preserves rating',
      () async {
        CommunityAuthService.instance = CommunityAuthService(
          config: originalAuth.config,
          storage: _UnreadableStorage(key),
        );
        await rateOnce();
        await expectWriterFailure();
      },
    );
  }

  test(
    'incomplete migration records a writer failure and preserves rating',
    () async {
      SharedPreferences.setMockInitialValues({});
      await rateOnce();
      await expectWriterFailure();
    },
  );

  for (final reload in [false, true]) {
    test(
      'prefs ${reload ? "reload" : "initial read"} failure preserves rating',
      () async {
        final prefs = _PrefsReadFailure();
        SharedPreferencesStorePlatform.instance = prefs;
        if (reload) await SharedPreferences.getInstance();
        prefs.failNextRead = true;
        await rateOnce();
        await expectWriterFailure();
      },
    );
  }

  test('v10 migration marker also permits personal-only rating', () async {
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.secureStorageV10Migrated: true,
    });
    await rateOnce();
    expect(calls, isEmpty);
    expect((await SharedPreferences.getInstance()).get(_failureKey), isNull);
  });
}
