// D290·D296·D298: 카카오 끊김 신호를 앱이 묻고 적용하는 흐름.
// 실제: CommunityAuthService(가짜 HTTP)·CommunityGate·CommunityStore·개인 DB·보안 저장소 mock.
// 가짜: Supabase auth HTTP, community-account HTTP(FakeAccountServer), 신호 함수 응답.
// 값은 모두 합성 값이다(회원번호·토큰·계정 id·연결 비밀).
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:safetyreport/services/sharing_restart_judge.dart'
    show RestartUnlinkCheck;

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/cloud_availability.dart';
import 'package:safetyreport/community/v3/client.dart' show V3Failure;
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/gate/kakao_unlink_signal.dart';
import 'package:safetyreport/community/soft_reset.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/widgets/kakao_unlink_notice.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/auth_protocol_adapter.dart';
import 'fake_account.dart';

const _member = '920001';
const _oldUser = '11111111-1111-4111-8111-111111111111';
const _newUser = '22222222-2222-4222-8222-222222222222';
const _oldLogin = 'login-old';
const _secret = 'c2VjcmV0LXNlY3JldC1zZWNyZXQtc2VjcmV0LXNlY3J';
const _probeKey = CommunityAuthService.kakaoUnlinkProbeKey;
const _connectionKey = CommunityGate.connectionStorageKey;

String _fingerprint(String userId) => sha256
    .convert(utf8.encode('sr-community-account|v1|$userId'))
    .toString()
    .substring(0, 32);

Report _report(int i) => Report(
  id: 'r-$i',
  reportNumber: 'SPP-2611-00002$i',
  name: '신호위반',
  date: '2026-11-0$i',
  responseDate: '2026-11-1$i',
  agency: '시험기관',
  manager: '담당',
  status: '수용',
  result: '수용',
  fineInfo: '',
  penaltyPoints: '',
  carNumber: '1$i가0000',
  law: '도로교통법 제5조',
  location: '시험 위치 $i',
  occurrenceDate: '2026-11-0$i',
  occurrenceTime: '08:0$i',
  reportContent: '본문 $i',
  processContent: '처리 $i',
  rating: null,
  ratingCause: '',
  pollStatus: '참여 가능',
);

/// Supabase auth 가짜. refresh 는 늘 거절된다(코드는 시험이 고른다).
class _Auth {
  final requests = <http.Request>[];
  String userId = _newUser;
  String refreshError = 'refresh_token_not_found';
  int get refreshCalls => requests
      .where((r) => r.url.queryParameters['grant_type'] == 'refresh_token')
      .length;
  late final client = MockClient((req) async {
    requests.add(req);
    switch (req.url.path) {
      case '/auth/v1/user':
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'id': userId,
              'user_metadata': {'nickname': '시험'},
              'identities': [
                {
                  'provider': 'kakao',
                  'id': _member,
                  'identity_data': {'provider_id': _member, 'sub': _member},
                },
              ],
            }),
          ),
          200,
        );
      case '/auth/v1/token':
        return http.Response(
          jsonEncode({'code': 400, 'error_code': refreshError, 'msg': 'x'}),
          400,
        );
      case '/auth/v1/logout':
        return http.Response('', 204);
    }
    return http.Response('not found', 404);
  });
}

/// 신호 함수 가짜. 받은 요청을 적고 시험이 정한 답을 준다.
class _Signal {
  final requests = <http.Request>[];
  Future<http.Response> Function(http.Request) answer = (_) async =>
      _json(200, {'protocol': 1, 'unlinked': false});

  /// 신호 함수 요청이면 답하고, 아니면 null(계정 서버 가짜로 넘긴다).
  Future<http.Response>? handle(http.Request req) {
    if (!req.url.path.endsWith('/${KakaoUnlinkSignal.route}')) return null;
    requests.add(req);
    return answer(req);
  }

  static http.Response _json(int status, Object body) =>
      http.Response.bytes(utf8.encode(jsonEncode(body)), status);
  void reply(int status, Object body) =>
      answer = (_) async => _json(status, body);
  void yes() => reply(200, {'protocol': 1, 'unlinked': true});
  void no() => reply(200, {'protocol': 1, 'unlinked': false});
}

/// 로컬 정리가 세션 지문을 읽는 순간(=정리 시작)에 한 번 끼어드는 서비스.
class _HookAuth extends CommunityAuthService {
  _HookAuth({super.config, super.client, super.storage, super.launcher});
  Future<void> Function()? onFingerprint;
  @override
  Future<String?> sessionFingerprint() async {
    final hook = onFingerprint;
    onFingerprint = null;
    if (hook != null) await hook();
    return super.sessionFingerprint();
  }
}

Future<void> _resetPersonalDb() async {
  await LocalDbService.closeDb();
  final path = await LocalDbService.getDbPath();
  await deleteDatabase(path);
  for (final ext in ['-wal', '-shm', '-journal']) {
    final f = File('$path$ext');
    if (f.existsSync()) await f.delete();
  }
}

Map<String, Object?> _session({
  String user = _oldUser,
  String login = _oldLogin,
  String access = 'acc-old',
  bool reauth = false,
  int? expiresAt,
}) => {
  'v': 1,
  'access_token': reauth ? '' : access,
  'refresh_token': reauth ? '' : 'ref-$access',
  'expires_at':
      expiresAt ??
      (reauth
          ? 0
          : DateTime.now()
                    .add(const Duration(hours: 1))
                    .millisecondsSinceEpoch ~/
                1000),
  'user_id': user,
  'login_instance': login,
  'display_name': '시험',
  'has_email': false,
  'connected_at': '2026-11-01T01:00:00Z',
  'state': reauth ? 'reauth_required' : 'active',
  'kakao_id': _member,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  const storage = FlutterSecureStorage();

  late Directory tmp;
  late String dbPath;
  late CommunityStore store;
  late _Auth fakeAuth;
  late _Signal signal;
  late _HookAuth auth;
  late Map<String, Object?> current;
  late FakeAccountServer server;
  final gates = <CommunityGate>[];

  _HookAuth newAuth() => _HookAuth(
    config: testAuthConfig(),
    client: fakeAuth.client,
    storage: storage,
    launcher: (_) async => true,
  );

  CommunityGate newGate({
    FlutterSecureStorage? secureStorage,
    bool storeAvailable = true,
  }) {
    final gate = CommunityGate(
      config: testAuthConfig(),
      auth: auth,
      store: storeAvailable ? store : null,
      secureStorage: secureStorage,
      accountClient: CommunityAccountClient(
        supabaseUrl: testAuthConfig().supabaseUrl,
        publishableKey: testAuthConfig().publishableKey,
        client: MockClient((req) async {
          final answered = signal.handle(req);
          if (answered != null) return answered;
          final copy = http.Request(req.method, req.url)
            ..headers.addAll(req.headers)
            ..bodyBytes = req.bodyBytes;
          return http.Response.fromStream(await server.client.send(copy));
        }),
      ),
      configStatus: () => 'ok',
      appMode: () => 'standalone',
      officialAccountId: () async => 'official',
    );
    gates.add(gate);
    return gate;
  }

  /// 앱을 껐다 켠 것처럼: 살아 있던 게이트를 닫고 서비스를 새로 읽는다.
  Future<void> restart() async {
    for (final gate in gates) {
      gate.dispose();
    }
    gates.clear();
    auth = newAuth();
    await auth.load();
  }

  /// 진행 중인 확인과 그 뒤에 이어 붙는 확인(세션 변화)이 모두 끝날 때까지 돈다.
  Future<void> quiesce(CommunityGate gate, {int rounds = 4}) async {
    for (var i = 0; i < rounds; i++) {
      await gate.refreshNow(silent: true);
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  Future<Map<String, dynamic>?> probe() async {
    final raw = await storage.read(key: _probeKey);
    return raw == null ? null : jsonDecode(raw) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>?> savedSession() async {
    final raw = await storage.read(key: CommunityAuthService.sessionKey);
    return raw == null ? null : jsonDecode(raw) as Map<String, dynamic>;
  }

  Future<void> seedConnection({String? namespace, String secret = _secret}) =>
      storage.write(
        key: _connectionKey,
        value: jsonEncode({
          'v': 1,
          'connection_id': 'connection-1',
          'connection_secret': secret,
          'dataset_key': 'dataset-1',
          'project_namespace':
              namespace ?? projectNamespace(testAuthConfig().supabaseUrl),
          'writer_epoch': 1,
        }),
      );

  Map<String, Object?> tokens(String access) => {
    'access_token': access,
    'refresh_token': 'ref-$access',
    'token_type': 'bearer',
    'expires_in': 3600,
    'expires_at':
        DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch ~/
        1000,
    'user': {'id': fakeAuth.userId},
  };

  /// 서버가 옛 토큰을 거절했다: 실제 갱신 → invalid grant → 칸 저장 → "다시 로그인".
  Future<void> refuseOldToken() async {
    final result = await auth.getAccessTokenResult(rejected: 'acc-old');
    expect(result.status, CommunityTokenStatus.reauthRequired);
  }

  /// 공유하던 폰의 값이 그대로인가(끄지 않았다).
  Future<void> expectSharingKept() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    expect(prefs.getBool(AppPrefsKeys.sharingSelected), isTrue);
    expect(await storage.read(key: _connectionKey), isNotNull);
    expect(
      (await store.context())!['contributor_fingerprint'],
      _fingerprint(_oldUser),
    );
    expect((await savedSession())!['user_id'], _oldUser);
  }

  Future<void> expectSharingOff(CommunityGate gate) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    expect(prefs.getBool(AppPrefsKeys.sharingSelected), isNull);
    expect(prefs.getBool(AppPrefsKeys.sharingHadValidConsent), isNull);
    expect(await storage.read(key: _connectionKey), isNull);
    expect(await store.activeContext(), isNull);
    expect((await store.context())?['contributor_fingerprint'], isNull);
    expect(await savedSession(), isNull);
    expect(await CommunityReset.pending(store), isNull);
    expect(await gate.mayQuerySharingResult(), MayQueryResult.no);
    expect(
      (await (await LocalDbService.db).rawQuery(
        'SELECT count(*) AS n FROM reports',
      )).first['n'],
      3,
      reason: 'personal reports are untouched',
    );
    expect(await LocalDbService.dbOwner(), _member);
  }

  setUp(() async {
    installAuthProtocolAdapter();
    tmp = await Directory.systemTemp.createTemp('kakao_unlink_signal_test');
    await databaseFactory.setDatabasesPath(tmp.path);
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.standaloneUsername: 'official',
      AppPrefsKeys.sharingSelected: true,
    });
    await _resetPersonalDb();
    FlutterSecureStorage.setMockInitialValues({
      CommunityAuthService.sessionKey: jsonEncode(_session()),
    });
    dbPath = '${tmp.path}/community.db';
    store = await CommunityStore.open(
      scopeRoot: '$dbPath.scope',
      path: dbPath,
      factory: databaseFactoryFfi,
    );
    fakeAuth = _Auth();
    signal = _Signal();
    auth = newAuth();
    await auth.load();
    for (var i = 1; i <= 3; i++) {
      await LocalDbService.upsertReport(_report(i), 'traffic', '자동차·교통위반-신호위반');
    }
    expect(await LocalDbService.adoptOwnerIfEmpty(_member), 'ok');
    current = statusJson(fingerprint: _fingerprint(_oldUser));
    server = FakeAccountServer(status: () => current);
  });

  tearDown(() async {
    for (final gate in gates) {
      gate.dispose();
    }
    gates.clear();
    CommunityReset.resetForTest();
    CommunityReset.pauseForegroundRetry();
    await CommunityStore.closeForTest(dbPath);
    await _resetPersonalDb();
    await tmp.delete(recursive: true);
    clearAuthProtocolAdapter();
  });

  /// 공유 중인 폰을 만든다(게이트 통과, 문맥·쓰기 연결 있음).
  Future<CommunityGate> sharingPhone() async {
    final gate = newGate();
    expect((await gate.refreshNow()).canEnter, isTrue);
    await seedConnection();
    expect(await store.activeContext(), isNotNull);
    return gate;
  }

  group('response classification', () {
    test('only 200 unlinked:true means unlinked', () {
      KakaoUnlinkAnswer c(int status, Object? body) =>
          KakaoUnlinkSignal.classify(
            status,
            body is String ? body : jsonEncode(body),
          );
      expect(
        c(200, {'protocol': 1, 'unlinked': true}),
        KakaoUnlinkAnswer.unlinked,
      );
      expect(
        c(200, {'protocol': 1, 'unlinked': false}),
        KakaoUnlinkAnswer.notUnlinked,
      );
      for (final odd in [
        {'protocol': 2, 'unlinked': true},
        {'unlinked': true},
        {'protocol': 1, 'unlinked': 'true'},
        {'protocol': 1, 'unlinked': 1},
        {'protocol': 1},
        'not json',
        '',
      ]) {
        expect(c(200, odd), KakaoUnlinkAnswer.noAnswer, reason: '$odd');
      }
      expect(
        c(401, {
          'error': {'code': 'auth_required'},
        }),
        KakaoUnlinkAnswer.cannotAsk,
      );
      expect(c(401, {'message': 'Invalid JWT'}), KakaoUnlinkAnswer.noAnswer);
      expect(c(401, ''), KakaoUnlinkAnswer.noAnswer);
      expect(
        c(400, {
          'error': {'code': 'invalid_request'},
        }),
        KakaoUnlinkAnswer.badRequest,
      );
      // 기다리라는 시간: 이 함수의 429·503 만. 앱이 서버 대기 중에 만들어 준 거절은 아니다.
      bool wait(int status, String body) =>
          KakaoUnlinkSignal.carriesOwnWait(status, body);
      expect(wait(429, '{"error":{"code":"rate_limited"}}'), isTrue);
      expect(wait(503, '{"error":{"code":"busy"}}'), isTrue);
      expect(wait(503, 'gateway'), isTrue);
      expect(
        wait(503, '{"error":{"code":"cloud_cooldown","retryable":true}}'),
        isFalse,
      );
      expect(wait(200, '{"protocol":1,"unlinked":false}'), isFalse);
      expect(wait(401, '{"error":{"code":"auth_required"}}'), isFalse);
      for (final status in [403, 404, 405, 408, 429, 500, 502, 503]) {
        expect(
          c(status, {'protocol': 1, 'unlinked': true}),
          KakaoUnlinkAnswer.noAnswer,
          reason: '$status',
        );
      }
    });
  });

  group('errors are not turned into "no answer"', () {
    CommunityAccountClient throwing(Object error) => CommunityAccountClient(
      supabaseUrl: testAuthConfig().supabaseUrl,
      publishableKey: testAuthConfig().publishableKey,
      client: MockClient((_) async => throw error),
    );

    test('where each error goes', () async {
      // 서버에 닿지 못함 → 답 없음.
      for (final error in <Object>[
        TimeoutException('slow'),
        const SocketException('down'),
        const HandshakeException('tls'),
        http.ClientException('reset'),
      ]) {
        final reply = await throwing(error).kakaoUnlinkCheck(accessToken: 't');
        expect(reply.answer, KakaoUnlinkAnswer.noAnswer, reason: '$error');
      }
      // 앱 안쪽 실패 → 종류를 가려 던진다.
      Future<KakaoUnlinkCheckFault> fault(Future<Object?> call) async {
        try {
          await call;
        } on KakaoUnlinkCheckFault catch (f) {
          return f;
        }
        fail('expected a fault');
      }

      var f = await fault(
        throwing(
          const V3Failure('context_mismatch', retryable: false),
        ).kakaoUnlinkCheck(accessToken: 't'),
      );
      expect((f.kind, f.detail), ('egressRefused', 'context_mismatch'));
      f = await fault(
        throwing(StateError('boom')).kakaoUnlinkCheck(accessToken: 't'),
      );
      expect((f.kind, f.detail), ('internalError', 'StateError'));
      f = await fault(
        throwing(StateError('unused')).kakaoUnlinkCheck(
          accessToken: 't',
          userId: _oldUser,
          connectionSecret: _secret,
        ),
      );
      expect((f.kind, f.detail), ('internalError', 'proof'));
      f = await fault(throwing(StateError('unused')).kakaoUnlinkCheck());
      expect((f.kind, f.detail), ('internalError', 'proof'));
      expect(f.toString(), isNot(anyOf(contains(_secret), contains(_oldUser))));
    });

    test('an internal failure is recorded apart from "no answer": sharing and '
        'slot kept, the check goes on, asked once per check', () async {
      final gate = await sharingPhone();
      signal.answer = (_) async => throw StateError('boom');
      await refuseOldToken();
      final before = signal.requests.length;
      await gate.refreshNow(silent: true);
      await quiesce(gate, rounds: 2);
      expect(gate.kakaoUnlinkFault, isNotNull);
      expect(gate.kakaoUnlinkFault!.kind, 'internalError');
      expect(signal.requests.length, greaterThan(before));
      expect((await probe())!['stage'], 'ask');
      await expectSharingKept();
      expect(
        gate.state.state,
        'kakao_reauth_required',
        reason: 'the rest of the check still ran',
      );
      expect(gate.kakaoUnlinkNoticePending, isFalse);
      // 서버가 답하면 그 기록은 사라지고 그 답을 따른다.
      signal.yes();
      await quiesce(gate);
      expect(gate.kakaoUnlinkFault, isNull);
      await expectSharingOff(gate);
    });
  });

  group('waits', () {
    late DateTime cloudNow;
    setUp(() {
      cloudNow = DateTime.now();
      CloudAvailability.shared = CloudAvailability(
        store,
        testAuthConfig().supabaseUrl,
        now: () => cloudNow,
      );
    });
    tearDown(() => CloudAvailability.shared = null);

    test('while the whole server is in a wait (maintenance), nothing is asked '
        'and the slot stays; asked once the wait is over', () async {
      await sharingPhone();
      // 게이트가 없는 동안 칸이 생기고 서버 대기가 시작된 뒤에 앱이 다시 뜬다
      // (묻기와 대기 시작이 겹치지 않게 순서를 고정한다).
      await restart();
      signal.yes();
      await refuseOldToken();
      // 다른 요청이 받은 서버 지시(503, 10분).
      await CloudAvailability.shared!.failed(
        statusCode: 503,
        retryAfterSeconds: 600,
      );
      expect(await CloudAvailability.shared!.coolingDown(), isTrue);
      final gate = newGate();
      await quiesce(gate, rounds: 3);
      expect(signal.requests, isEmpty);
      expect(
        gate.kakaoUnlinkHeldBy,
        'cloudWait',
        reason: 'the gate itself held back; it did not try and get refused',
      );
      expect((await probe())!['stage'], 'ask');
      await expectSharingKept();

      cloudNow = cloudNow.add(const Duration(hours: 2));
      expect(await CloudAvailability.shared!.coolingDown(), isFalse);
      await quiesce(gate);
      expect(signal.requests.length, 1);
      expect(
        await store.meta(CommunityGate.kakaoUnlinkRetryAtKey),
        isNull,
        reason:
            'the app-made refusal during the server wait is not this '
            "function's own wait",
      );
      await expectSharingOff(gate);
    });

    for (final status in [429, 503]) {
      test(
        'the signal function\'s own $status + Retry-After: asking waits that '
        'long, other community requests are not put on hold',
        () async {
          final gate = await sharingPhone();
          signal.answer = (_) async => http.Response(
            '{"error":{"code":"rate_limited"}}',
            status,
            headers: {'retry-after': '600'},
          );
          await refuseOldToken();
          await quiesce(gate, rounds: 3);
          expect(signal.requests.length, 1, reason: 'Retry-After is followed');
          expect(
            await CloudAvailability.shared!.coolingDown(),
            isFalse,
            reason: 'uploads and status reads are not paused by this limit',
          );
          // 값으로: 그 직후의 상태 확인 요청이 실제로 서버에 닿는다(대기 거절이 아니다).
          final statusBefore = server.statusCalls;
          await server.accountClient().status(accessToken: 'any');
          expect(server.statusCalls, statusBefore + 1);
          expect(await CloudAvailability.shared!.consecutiveFailures(), 0);
          expect((await probe())!['stage'], 'ask');
          await expectSharingKept();

          // 대기는 받은 때부터 600초다(시험이 걸린 시간만큼 여유를 둔다).
          gate.kakaoUnlinkNow = () =>
              DateTime.now().add(const Duration(seconds: 300));
          await quiesce(gate, rounds: 2);
          expect(signal.requests.length, 1);
          expect(gate.kakaoUnlinkHeldBy, 'retryWait');

          signal.yes();
          gate.kakaoUnlinkNow = () =>
              DateTime.now().add(const Duration(seconds: 601));
          await quiesce(gate);
          expect(signal.requests.length, 2);
          await expectSharingOff(gate);
        },
      );
    }
  });

  group('token saved at the invalid-grant spot', () {
    test('saved before the token is wiped, bound to that session', () async {
      await refuseOldToken();
      expect(await probe(), {
        'v': 1,
        'user_id': _oldUser,
        'login_instance': _oldLogin,
        'access_token': 'acc-old',
        'stage': 'ask',
      });
      final session = (await savedSession())!;
      expect(session['access_token'], '');
      expect(session['state'], 'reauth_required');
    });

    test(
      'a failed save keeps the token (the next refresh comes back here)',
      () async {
        final failing = _FailingStorage(_probeKey);
        final service = CommunityAuthService(
          config: testAuthConfig(),
          client: fakeAuth.client,
          storage: failing,
          launcher: (_) async => true,
        );
        await service.load();
        final result = await service.getAccessTokenResult(rejected: 'acc-old');
        expect(result.status, CommunityTokenStatus.temporarilyUnavailable);
        final session = (await savedSession())!;
        expect(session['access_token'], 'acc-old');
        expect(session['state'], 'active');
        expect(await probe(), isNull);
        // 저장이 되면 그때 지운다.
        failing.failing = false;
        final again = await service.getAccessTokenResult(rejected: 'acc-old');
        expect(again.status, CommunityTokenStatus.reauthRequired);
        expect((await probe())!['access_token'], 'acc-old');
      },
    );

    test(
      'user_banned refresh: token kept, slot saved, asked, yes turns sharing off',
      () async {
        final gate = await sharingPhone();
        fakeAuth.refreshError = 'user_banned';
        signal.yes();
        final result = await auth.getAccessTokenResult(rejected: 'acc-old');
        expect(result.status, CommunityTokenStatus.temporarilyUnavailable);
        expect((await savedSession())!['access_token'], 'acc-old');
        expect((await probe())!['stage'], 'ask');
        await quiesce(gate);
        expect(signal.requests.length, 1);
        expect(
          signal.requests.single.headers['Authorization'],
          'Bearer acc-old',
        );
        await expectSharingOff(gate);
      },
    );

    test(
      'user_banned and the server says no: sharing kept, asked once a day',
      () async {
        final gate = await sharingPhone();
        fakeAuth.refreshError = 'user_banned';
        await auth.getAccessTokenResult(rejected: 'acc-old');
        await quiesce(gate);
        expect(signal.requests.length, 1);
        expect(await probe(), isNull);
        // 다음 갱신이 다시 칸을 만들어도 하루 안에는 묻지 않는다.
        await auth.getAccessTokenResult(rejected: 'acc-old');
        expect((await probe())!['stage'], 'ask');
        await quiesce(gate);
        expect(signal.requests.length, 1);
        await expectSharingKept();
        gate.kakaoUnlinkNow = () =>
            DateTime.now().add(const Duration(hours: 24, minutes: 1));
        await quiesce(gate, rounds: 1);
        expect(signal.requests.length, 2);
      },
    );
  });

  test(
    'restart checks unlink while the sharing store is unavailable',
    () async {
      await refuseOldToken();
      final gate = newGate(storeAvailable: false);
      signal.yes();

      expect(
        await gate.checkKakaoUnlinkForSharingRestart(),
        RestartUnlinkCheck.unlinked,
      );
      expect(signal.requests, hasLength(1));
      expect((await probe())?['stage'], 'confirmed');
      expect(await LocalDbService.dbOwner(), _member);
    },
  );

  group('asking', () {
    test('yes is applied to the asked session: sharing off, asked once, '
        'request is the token proof only', () async {
      final gate = await sharingPhone();
      signal.yes();
      await refuseOldToken();
      await quiesce(gate);

      expect(signal.requests.length, 1);
      final req = signal.requests.single;
      expect(req.method, 'POST');
      expect(req.headers['Authorization'], 'Bearer acc-old');
      expect(req.headers['apikey'], 'sb_publishable_test');
      expect(jsonDecode(req.body), {'protocol': 1});

      await expectSharingOff(gate);
      expect(auth.state.value.phase, CommunityAccountPhase.disconnected);
      expect(gate.state.state, 'kakao_required');
      expect((await probe())!['stage'], 'notice');
      expect((await probe())!.containsKey('access_token'), isFalse);

      // 그 뒤로는 묻지 않는다.
      await quiesce(gate);
      expect(signal.requests.length, 1);
    });

    for (final (label, status, body) in [
      ('404 (function not deployed)', 404, 'not found'),
      ('429', 429, '{"error":{"code":"rate_limited"}}'),
      ('503', 503, '{"error":{"code":"busy"}}'),
      ('500', 500, 'oops'),
      ('401 without our code (gateway)', 401, '{"message":"Invalid JWT"}'),
      ('200 with an unreadable body', 200, '<html>'),
    ]) {
      test(
        'no answer — $label: sharing kept, slot kept, asked again',
        () async {
          final gate = await sharingPhone();
          signal.answer = (_) async => http.Response(body, status);
          await refuseOldToken();
          await quiesce(gate, rounds: 3);
          expect(signal.requests.length, greaterThanOrEqualTo(2));
          expect((await probe())!['stage'], 'ask');
          expect((await probe())!['access_token'], 'acc-old');
          await expectSharingKept();
          expect(gate.kakaoUnlinkNoticePending, isFalse);
          // 서버가 답하기 시작하면 그 칸으로 "예"를 받는다.
          signal.yes();
          await quiesce(gate);
          await expectSharingOff(gate);
        },
      );
    }

    test('no answer — network error: sharing kept, slot kept', () async {
      final gate = await sharingPhone();
      signal.answer = (_) async => throw const SocketException('down');
      await refuseOldToken();
      await quiesce(gate, rounds: 3);
      expect(signal.requests.length, greaterThanOrEqualTo(2));
      expect((await probe())!['stage'], 'ask');
      await expectSharingKept();
    });

    for (final (label, status, body) in [
      ('false', 200, '{"protocol":1,"unlinked":false}'),
      ('401 auth_required', 401, '{"error":{"code":"auth_required"}}'),
    ]) {
      test(
        '$label: slot cleared, sharing kept, token not asked again',
        () async {
          final gate = await sharingPhone();
          signal.answer = (_) async => http.Response(body, status);
          await refuseOldToken();
          await gate.refreshNow(silent: true);
          expect(await probe(), isNull);
          await expectSharingKept();
          expect(auth.state.value.phase, CommunityAccountPhase.reauthRequired);
          expect(
            signal.requests
                .where((r) => r.headers['Authorization'] != null)
                .length,
            1,
          );
          expect(gate.kakaoUnlinkNoticePending, isFalse);
        },
      );
    }

    test('400: slot kept, not repeated until a day later', () async {
      final gate = await sharingPhone();
      signal.reply(400, {
        'error': {'code': 'invalid_request'},
      });
      await refuseOldToken();
      await quiesce(gate);
      expect(signal.requests.length, 1);
      expect((await probe())!['stage'], 'ask');
      await expectSharingKept();
      gate.kakaoUnlinkNow = () =>
          DateTime.now().add(const Duration(hours: 24, minutes: 1));
      await quiesce(gate, rounds: 1);
      expect(signal.requests.length, 2);
    });

    test(
      'asked once in one check even when the first ask got no answer',
      () async {
        // 세션은 아직 살아 보이고(토큰 만료), 앞서 저장된 칸이 있다: 확인 시작 때 한 번
        // 묻고(답 없음), 같은 확인의 갱신이 invalid grant 로 끝나 토큰 없음 갈래에 온다.
        await storage.write(
          key: CommunityAuthService.sessionKey,
          value: jsonEncode(_session(expiresAt: 1)),
        );
        await storage.write(
          key: _probeKey,
          value: jsonEncode({
            'v': 1,
            'user_id': _oldUser,
            'login_instance': _oldLogin,
            'access_token': 'acc-old',
            'stage': 'ask',
          }),
        );
        auth = newAuth();
        await auth.load();
        final gate = newGate();
        signal.reply(503, {
          'error': {'code': 'busy'},
        });
        final check = gate.refreshNow(silent: true);
        await check;
        expect(
          fakeAuth.refreshCalls,
          1,
          reason: 'the check reached the refresh',
        );
        expect(signal.requests.length, 1);
        expect(auth.state.value.phase, CommunityAccountPhase.reauthRequired);
        // 세션 변화로 이어 붙은 확인이 끝난 뒤 정리한다.
        await quiesce(gate, rounds: 2);
      },
    );

    test('a pending withdrawal is asked too, and yes ends it', () async {
      final gate = await sharingPhone();
      await gate.recordLocalRevocation(client: server.accountClient());
      CommunityReset.pauseForegroundRetry();
      expect(await CommunityReset.pending(store), isNotNull);
      await seedConnection();
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(AppPrefsKeys.sharingSelected, true);

      signal.no();
      await refuseOldToken();
      await gate.refreshNow(silent: true);
      await quiesce(gate, rounds: 2);
      expect(signal.requests.length, 1, reason: 'asked before the hold');
      expect(gate.state.state, 'revoke_pending');
      expect(await CommunityReset.pending(store), isNotNull);

      // 하루 뒤 연결 비밀로 다시 묻고 "예"를 받는다.
      signal.yes();
      gate.kakaoUnlinkNow = () =>
          DateTime.now().add(const Duration(hours: 24, minutes: 1));
      await quiesce(gate);
      expect(signal.requests.length, 2);
      await expectSharingOff(gate);
      expect(gate.state.state, 'kakao_required');
    });
  });

  group('yes only for the asked session', () {
    test(
      'a new login finished while asking: new session and sharing untouched',
      () async {
        final gate = await sharingPhone();
        signal.answer = (_) async {
          // 답을 기다리는 사이 사용자가 다시 로그인을 끝냈다(새 계정).
          expect(
            await auth.offerAuthenticationTokens(tokens('acc-new')),
            CommunityLinkOutcome.confirmRequired,
          );
          expect(await auth.confirmCandidate(), isTrue);
          return http.Response('{"protocol":1,"unlinked":true}', 200);
        };
        await refuseOldToken();
        await quiesce(gate);

        expect(signal.requests.length, 1);
        final session = (await savedSession())!;
        expect(session['user_id'], _newUser);
        expect(session['access_token'], 'acc-new');
        expect(session['state'], 'active');
        expect(auth.state.value.phase, CommunityAccountPhase.connected);
        expect(await probe(), isNull, reason: 'the answer is dropped');
        final prefs = await SharedPreferences.getInstance();
        await prefs.reload();
        expect(prefs.getBool(AppPrefsKeys.sharingSelected), isTrue);
        expect(await storage.read(key: _connectionKey), isNotNull);
        expect(gate.kakaoUnlinkNoticePending, isFalse);
        expect(await auth.takeKakaoUnlinkNotice(), isFalse);
      },
    );

    test(
      'a login that starts during the cleanup is not cut: candidate and '
      'session stay, the new login then finishes and keeps its session',
      () async {
        final gate = await sharingPhone();
        signal.answer = (_) async {
          // "예"가 온 뒤, 로컬 정리가 시작되는 순간 새 로그인의 후보가 생긴다.
          auth.onFingerprint = () async {
            expect(
              await auth.offerAuthenticationTokens(tokens('acc-new')),
              CommunityLinkOutcome.confirmRequired,
            );
          };
          return http.Response('{"protocol":1,"unlinked":true}', 200);
        };
        await refuseOldToken();
        await gate.refreshNow(silent: true);
        await quiesce(gate, rounds: 2);

        // 세션 끊기는 멈췄다: 옛 세션(다시 로그인 필요)과 후보가 그대로다.
        expect((await probe())!['stage'], 'confirmed');
        expect((await savedSession())!['user_id'], _oldUser);
        expect(auth.state.value.phase, CommunityAccountPhase.confirmRequired);
        expect(auth.state.value.candidate, isNotNull);
        expect(gate.kakaoUnlinkNoticePending, isFalse);
        expect(
          fakeAuth.requests.where((r) => r.url.path == '/auth/v1/logout'),
          isEmpty,
          reason: 'the candidate was not logged out',
        );

        expect(await auth.confirmCandidate(), isTrue);
        await quiesce(gate);
        final session = (await savedSession())!;
        expect(session['user_id'], _newUser);
        expect(session['state'], 'active');
        expect(await probe(), isNull);
        expect(gate.kakaoUnlinkNoticePending, isFalse);
        expect(await gate.mayQuerySharingResult(), MayQueryResult.yes);
        expect(signal.requests.length, 1);
      },
    );

    test('login confirmation waits for a running apply', () async {
      final order = <String>[];
      final release = Completer<void>();
      final apply = auth.runKakaoUnlinkApply(() async {
        order.add('apply-start');
        await release.future;
        order.add('apply-end');
      });
      await auth.offerAuthenticationTokens(tokens('acc-new'));
      final confirm = auth.confirmCandidate().then((ok) {
        order.add('confirmed');
        return ok;
      });
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect((await savedSession())!['user_id'], _oldUser);
      expect(order, ['apply-start']);
      release.complete();
      await apply;
      expect(await confirm, isTrue);
      expect(order, ['apply-start', 'apply-end', 'confirmed']);
      expect((await savedSession())!['user_id'], _newUser);
    });

    test(
      'pending browser login: waits while fresh, proceeds once abandoned',
      () async {
        final gate = await sharingPhone();
        signal.yes();
        await storage.write(
          key: CommunityAuthService.pendingLoginKey,
          value: jsonEncode({
            'v': 1,
            'attempt_id': 'attempt',
            'verifier': 'v' * 43,
            'started_at': DateTime.now().millisecondsSinceEpoch,
          }),
        );
        await refuseOldToken();
        await quiesce(gate);
        expect(signal.requests.length, 1);
        expect((await probe())!['stage'], 'confirmed');
        expect((await savedSession())!['user_id'], _oldUser);
        await expectSharingKept();

        // 브라우저에서 돌아오지 않은 로그인(10분 지남)은 막지 않는다.
        await storage.write(
          key: CommunityAuthService.pendingLoginKey,
          value: jsonEncode({
            'v': 1,
            'attempt_id': 'attempt',
            'verifier': 'v' * 43,
            'started_at': DateTime.now()
                .subtract(const Duration(minutes: 11))
                .millisecondsSinceEpoch,
          }),
        );
        await quiesce(gate);
        await expectSharingOff(gate);
        expect(signal.requests.length, 1, reason: 'not asked again');
      },
    );

    test('retire refuses a session that is not the confirmed one', () async {
      final confirmed = await auth.confirmKakaoUnlink(_oldUser, _oldLogin);
      await auth.offerAuthenticationTokens(tokens('acc-new'));
      expect(await auth.confirmCandidate(), isTrue);
      await expectLater(
        auth.retireKakaoUnlinkedSession(confirmed),
        throwsA(
          isA<AuthFenceWait>().having(
            (e) => e.code,
            'code',
            'auth_session_changed',
          ),
        ),
      );
      expect((await savedSession())!['user_id'], _newUser);
      expect(auth.state.value.phase, CommunityAccountPhase.connected);
    });
  });

  group('resuming after the app was closed', () {
    test(
      'closed after the yes was recorded: applied on restart without asking',
      () async {
        await sharingPhone();
        await refuseOldToken();
        await auth.confirmKakaoUnlink(_oldUser, _oldLogin);
        await restart();
        final gate = newGate();
        await quiesce(gate);
        expect(signal.requests, isEmpty);
        await expectSharingOff(gate);
        expect((await probe())!['stage'], 'notice');
        expect(gate.kakaoUnlinkNoticePending, isTrue);
      },
    );

    test('closed after the session was cut: finished on restart', () async {
      await sharingPhone();
      await refuseOldToken();
      final confirmed = await auth.confirmKakaoUnlink(_oldUser, _oldLogin);
      await auth.retireKakaoUnlinkedSession(confirmed);
      expect(await savedSession(), isNull);
      expect((await probe())!['stage'], 'confirmed');
      await restart();
      final gate = newGate();
      await quiesce(gate);
      expect(signal.requests, isEmpty);
      await expectSharingOff(gate);
      expect((await probe())!['stage'], 'notice');
    });

    test('cleanup fails midway: slot stays, next check finishes it', () async {
      await sharingPhone();
      await restart();
      // 쓰기 연결 칸을 지우는 단계(로컬 정리의 중간)가 실패하는 저장소.
      final failing = _FailingStorage(_connectionKey);
      final gate = newGate(secureStorage: failing);
      signal.yes();
      await refuseOldToken();
      await quiesce(gate, rounds: 2);
      expect((await probe())!['stage'], 'confirmed');
      expect((await savedSession())!['user_id'], _oldUser);
      expect(await storage.read(key: _connectionKey), isNotNull);
      expect(gate.kakaoUnlinkNoticePending, isFalse);
      failing.failing = false;
      await quiesce(gate);
      await expectSharingOff(gate);
      expect(signal.requests.length, 1);
    });
  });

  group('older phone: token already wiped (connection proof)', () {
    setUp(() async {
      await storage.write(
        key: CommunityAuthService.sessionKey,
        value: jsonEncode(_session(reauth: true)),
      );
      auth = newAuth();
      await auth.load();
      await seedConnection();
      await store.setMeta('k', 'v');
    });

    test(
      'asks with user id + connection secret and no token; yes turns off',
      () async {
        final gate = newGate();
        signal.yes();
        await quiesce(gate);
        expect(signal.requests.length, 1);
        final req = signal.requests.single;
        expect(req.headers.containsKey('Authorization'), isFalse);
        expect(req.headers['apikey'], 'sb_publishable_test');
        expect(jsonDecode(req.body), {
          'protocol': 1,
          'user_id': _oldUser,
          'connection_secret': _secret,
        });
        final prefs = await SharedPreferences.getInstance();
        await prefs.reload();
        expect(prefs.getBool(AppPrefsKeys.sharingSelected), isNull);
        expect(await storage.read(key: _connectionKey), isNull);
        expect(await savedSession(), isNull);
        expect((await probe())!['stage'], 'notice');
        expect(gate.state.state, 'kakao_required');
      },
    );

    test(
      'no is not kept: asked again a day later, then yes turns off',
      () async {
        final gate = newGate();
        signal.no();
        await quiesce(gate);
        expect(signal.requests.length, 1, reason: 'not on every check');
        expect((await savedSession())!['state'], 'reauth_required');
        expect(await storage.read(key: _connectionKey), isNotNull);
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getBool(AppPrefsKeys.sharingSelected), isTrue);
        expect(
          (jsonDecode((await store.meta(CommunityGate.kakaoUnlinkAskedKey))!)
                  as Map)
              .keys,
          unorderedEquals(['scope', 'at']),
          reason: 'only when it was asked is stored, never the answer',
        );

        gate.kakaoUnlinkNow = () =>
            DateTime.now().add(const Duration(hours: 23));
        await quiesce(gate, rounds: 2);
        expect(signal.requests.length, 1);

        signal.yes();
        gate.kakaoUnlinkNow = () =>
            DateTime.now().add(const Duration(hours: 24, minutes: 1));
        await quiesce(gate);
        expect(signal.requests.length, 2);
        expect(await savedSession(), isNull);
        expect(await storage.read(key: _connectionKey), isNull);
      },
    );

    test(
      'a damaged secret or user id is not sent; a good value is asked',
      () async {
        expect(_secret.length, 43);
        await seedConnection(secret: '${_secret}x');
        final gate = newGate();
        signal.yes();
        await quiesce(gate, rounds: 2);
        expect(signal.requests, isEmpty);

        await seedConnection();
        await storage.write(
          key: CommunityAuthService.sessionKey,
          value: jsonEncode(_session(user: 'not-a-uuid', reauth: true)),
        );
        await auth.load();
        await quiesce(gate, rounds: 2);
        expect(signal.requests, isEmpty);
        expect((await savedSession())!['state'], 'reauth_required');
        expect(await storage.read(key: _connectionKey), isNotNull);

        // 닫아 두지 않는다: 값이 맞으면 바로 묻는다.
        await storage.write(
          key: CommunityAuthService.sessionKey,
          value: jsonEncode(_session(reauth: true)),
        );
        await auth.load();
        await quiesce(gate);
        expect(signal.requests.length, 1);
        expect(await savedSession(), isNull);
      },
    );

    test(
      'no answer: asked again on the next check, nothing turned off',
      () async {
        final gate = newGate();
        signal.reply(503, {
          'error': {'code': 'busy'},
        });
        await quiesce(gate, rounds: 3);
        expect(signal.requests.length, greaterThanOrEqualTo(2));
        expect((await savedSession())!['state'], 'reauth_required');
        expect(await storage.read(key: _connectionKey), isNotNull);
        expect(await probe(), isNull);
      },
    );

    test('not asked without a connection, with another server\'s connection, '
        'or while the session is fine', () async {
      await seedConnection(namespace: 'another-server');
      final gate = newGate();
      signal.yes();
      await quiesce(gate, rounds: 2);
      expect(signal.requests, isEmpty);

      await storage.delete(key: _connectionKey);
      await quiesce(gate, rounds: 2);
      expect(signal.requests, isEmpty);

      await seedConnection();
      await storage.write(
        key: CommunityAuthService.sessionKey,
        value: jsonEncode(_session()),
      );
      await auth.load();
      await quiesce(gate, rounds: 2);
      expect(signal.requests, isEmpty);
      expect((await savedSession())!['state'], 'active');
    });
  });

  group('one-time notice (D296)', () {
    test('the sentence is exactly the approved one', () {
      expect(
        kakaoUnlinkNoticeText,
        '카카오 연결이 끊겨 커뮤니티 동의가 철회되었습니다. 다시 커뮤니티 신고지도에 제공하려면 동의과정을 진행해주세요.',
      );
    });

    testWidgets('shown once after the apply, leads to the sharing setup', (
      tester,
    ) async {
      late CommunityGate gate;
      await tester.runAsync(() async {
        gate = await sharingPhone();
        signal.yes();
        await refuseOldToken();
        await quiesce(gate);
      });
      expect(gate.kakaoUnlinkNoticePending, isTrue);

      Widget app() => MaterialApp(
        home: Scaffold(
          body: KakaoUnlinkNotice(
            gate: gate,
            setupBuilder: (_) => const Scaffold(body: Text('setup-screen')),
          ),
        ),
      );
      Future<void> settle() async {
        for (var i = 0; i < 20; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump();
        }
      }

      await tester.pumpWidget(app());
      await settle();
      expect(find.text(kakaoUnlinkNoticeText), findsOneWidget);
      expect(gate.kakaoUnlinkNoticePending, isFalse);
      await tester.runAsync(() async {
        expect(await probe(), isNull);
      });

      await tester.tap(find.byKey(const Key('kakaoUnlinkNoticeOpenSetup')));
      await tester.pumpAndSettle();
      expect(find.text('setup-screen'), findsOneWidget);
      expect(find.text(kakaoUnlinkNoticeText), findsNothing);

      // 다시 확인해도, 화면을 새로 띄워도 또 뜨지 않는다.
      await tester.runAsync(() => quiesce(gate, rounds: 2));
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(app());
      await settle();
      expect(find.text(kakaoUnlinkNoticeText), findsNothing);
      expect(gate.kakaoUnlinkNoticePending, isFalse);
    });

    test('not shown to someone who already logged in again', () async {
      await auth.markKakaoUnlinkNotice(
        await auth.confirmKakaoUnlink(_oldUser, _oldLogin),
      );
      final gate = newGate();
      await quiesce(gate, rounds: 1);
      expect(gate.kakaoUnlinkNoticePending, isFalse);
      expect(await probe(), isNull);
    });
  });
}

/// 한 키의 쓰기만 실패시키는 보안 저장소.
class _FailingStorage extends FlutterSecureStorage {
  _FailingStorage(this.key);
  final String key;
  bool failing = true;
  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) {
    if (failing && key == this.key) throw StateError('write failed');
    return super.write(
      key: key,
      value: value,
      iOptions: iOptions,
      aOptions: aOptions,
      lOptions: lOptions,
      webOptions: webOptions,
      mOptions: mOptions,
      wOptions: wOptions,
    );
  }

  @override
  Future<void> delete({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) {
    if (failing && key == this.key) throw StateError('delete failed');
    return super.delete(
      key: key,
      iOptions: iOptions,
      aOptions: aOptions,
      lOptions: lOptions,
      webOptions: webOptions,
      mOptions: mOptions,
      wOptions: wOptions,
    );
  }
}
