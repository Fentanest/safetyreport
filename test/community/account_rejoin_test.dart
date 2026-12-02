// D282-1: 카카오 연결 끊기·탈퇴 때 서버 계정을 지운다. 같은 카카오로 다시 로그인하면 서버 사용자 id 가
// 새로 생긴다. 통합 시험: 계정 삭제 → 같은 카카오 재로그인 → 재동의 → 전체 다시 올림이 개인 자료를
// 지우지 않고 끝나는지(M-a·M-b·M-c를 한 흐름에서). 철회를 누른 채 계정이 지워진 경우도 함께 본다.
// 실제: CommunityAuthService(가짜 HTTP)·CommunityGate·CommunityStore·개인 DB(LocalDbService).
// 가짜: Supabase auth HTTP, community-account HTTP(FakeAccountServer), 전체 올림의 수집기.
// 값은 모두 합성 값이다(회원번호·토큰·계정 id).
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:flutter/material.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/notify/user_action_notifier.dart';
import 'package:safetyreport/widgets/community_account_card.dart';
import 'package:flutter/services.dart';
import 'package:safetyreport/screens/sharing_setup_screen.dart';
import 'package:safetyreport/community/gate/access_evidence.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/community/soft_reset.dart';
import 'package:safetyreport/community/upload/persistent_share_upload_service.dart';
import 'package:safetyreport/community/upload/share_full_sync_job.dart';
import 'package:safetyreport/community/upload/share_job_progress.dart';
import 'package:safetyreport/community/upload/share_upload_service.dart';
import 'package:safetyreport/community/upload/upload_background.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/notification_access.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/auth_protocol_adapter.dart';
import 'fake_account.dart';

const _member = '920001';
const _deletedUser = 'user-deleted';
const _newUser = 'user-new';

String _fingerprint(String userId) => sha256
    .convert(utf8.encode('sr-community-account|v1|$userId'))
    .toString()
    .substring(0, 32);

Report _report(int i) => Report(
  id: 'r-$i',
  reportNumber: 'SPP-2611-00001$i',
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

/// Supabase auth 가짜. 지워진 계정의 refresh 는 거절된다.
class _Auth {
  final requests = <http.Request>[];
  String userId = _deletedUser;

  /// false: 그 사용자에게 카카오 identity 가 없다(끊는 순간과 겹친 로그인으로 옛 계정에 생긴 세션, 설계 3-3).
  bool kakaoIdentity = true;

  /// true: 세션이 살아 있어 refresh 가 새 토큰을 준다.
  bool refreshOk = false;

  /// refresh 거절 코드. 기본은 세션이 지워진 경우(실측). 정리 전 경합 세션의 refresh 는
  /// 실측이 없어 `user_banned`(세션은 있고 사용자는 막힘)도 따로 본다.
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
                if (kakaoIdentity)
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
      case '/auth/v1/token' when refreshOk:
        return http.Response(
          jsonEncode({
            'access_token': 'acc-renewed',
            'refresh_token': 'ref-renewed',
            'token_type': 'bearer',
            'expires_in': 3600,
            'expires_at':
                DateTime.now()
                    .add(const Duration(hours: 1))
                    .millisecondsSinceEpoch ~/
                1000,
            'user': {'id': userId},
          }),
          200,
        );
      case '/auth/v1/token':
        // GoTrue v2.197.0: 지워지는 중·지워진 계정의 refresh token(설계 3-3, 검토 실측).
        return http.Response(
          jsonEncode({
            'code': 400,
            'error_code': refreshError,
            'msg': 'Invalid Refresh Token: Refresh Token Not Found',
          }),
          400,
        );
      case '/auth/v1/logout':
        return http.Response('', 204);
    }
    return http.Response('not found', 404);
  });
}

/// 공유 화면 시험용 게이트: 다시 확인하면 진짜 게이트가 하는 일(거절된 토큰을 세션에 돌려줌,
/// 위 'old token refused' 시험이 진짜 게이트로 확인)만 한다. SQLite 를 쓰지 않는다.
class _RecheckGate extends CommunityGate {
  _RecheckGate(this._session, CommunityAccountClient client)
    : super(
        config: testAuthConfig(),
        auth: _session,
        accountClient: client,
        configStatus: () => 'ok',
        appMode: () => 'standalone',
        officialAccountId: () async => 'official',
      );
  final CommunityAuthService _session;
  int rechecks = 0;
  @override
  bool get canEnter => false;
  @override
  GateState get state =>
      const GateState(state: 'consent_required', canEnter: false);
  @override
  Future<GateState> refreshNow({bool silent = false}) async {
    rechecks++;
    await _session.getAccessTokenResult(rejected: 'acc-deleted');
    return state;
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

Future<int> _reportCount() async =>
    (await (await LocalDbService.db).rawQuery(
          'SELECT count(*) AS n FROM reports',
        )).first['n']
        as int;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory tmp;
  late String dbPath;
  late CommunityStore store;
  late _Auth fakeAuth;
  late CommunityAuthService auth;
  late Map<String, Object?> current;
  late FakeAccountServer server;
  final now = DateTime.now();

  setUp(() async {
    installAuthProtocolAdapter();
    tmp = await Directory.systemTemp.createTemp('account_rejoin_test');
    await databaseFactory.setDatabasesPath(tmp.path);
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.standaloneUsername: 'official',
      AppPrefsKeys.sharingSelected: true,
    });
    await _resetPersonalDb();
    final expires = now.add(const Duration(hours: 1));
    FlutterSecureStorage.setMockInitialValues({
      CommunityAuthService.sessionKey: jsonEncode({
        'v': 1,
        'access_token': 'acc-deleted',
        'refresh_token': 'ref-deleted',
        'expires_at': expires.millisecondsSinceEpoch ~/ 1000,
        'user_id': _deletedUser,
        'login_instance': 'login-deleted',
        'display_name': '시험',
        'has_email': false,
        'connected_at': '2026-11-01T01:00:00Z',
        'state': 'active',
        'kakao_id': _member,
      }),
    });
    dbPath = '${tmp.path}/community.db';
    store = await CommunityStore.open(
      scopeRoot: '$dbPath.scope',
      path: dbPath,
      factory: databaseFactoryFfi,
    );
    fakeAuth = _Auth();
    auth = CommunityAuthService(
      config: testAuthConfig(),
      client: fakeAuth.client,
      storage: const FlutterSecureStorage(),
      launcher: (_) async => true,
    );
    await auth.load();
    // 이 폰의 개인 신고 자료: 카카오 회원 _member 의 것.
    for (var i = 1; i <= 3; i++) {
      await LocalDbService.upsertReport(_report(i), 'traffic', '자동차·교통위반-신호위반');
    }
    expect(await LocalDbService.adoptOwnerIfEmpty(_member), 'ok');
    current = statusJson(fingerprint: _fingerprint(_deletedUser));
    server = FakeAccountServer(status: () => current);
  });

  tearDown(() async {
    CommunityReset.resetForTest();
    CommunityReset.pauseForegroundRetry();
    await CommunityStore.closeForTest(dbPath);
    await _resetPersonalDb();
    await tmp.delete(recursive: true);
    clearAuthProtocolAdapter();
  });

  Future<GateState> settle(
    CommunityGate gate,
    bool Function(GateState) done,
  ) async {
    for (var i = 0; i < 100; i++) {
      final state = await gate.refreshNow();
      if (done(state)) return state;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    return gate.state;
  }

  for (final withdrawalPending in [false, true]) {
    test(
      'account deleted ${withdrawalPending ? 'while a withdrawal was pending' : 'by Kakao unlink'}'
      ' → same Kakao login → consent → full upload, personal reports kept',
      () async {
        final gate = CommunityGate(
          config: testAuthConfig(),
          auth: auth,
          store: store,
          accountClient: server.accountClient(),
          configStatus: () => 'ok',
          appMode: () => 'standalone',
          officialAccountId: () async => 'official',
        );
        addTearDown(gate.dispose);

        // 1. 지워질 계정으로 공유하던 폰.
        expect((await gate.refreshNow()).canEnter, isTrue);
        expect(
          (await store.activeContext())!['contributor_fingerprint'],
          _fingerprint(_deletedUser),
        );
        if (withdrawalPending) {
          await CommunityReset.begin(
            store,
            'grant-1',
            auth: auth,
            client: server.accountClient(),
          );
          // 철회 요청이 서버에 닿기 전에 카카오 쪽에서 계정이 지워졌다.
          CommunityReset.pauseForegroundRetry();
          expect((await CommunityReset.pending(store))!['kakao_id'], _member);
        }

        // 2. 서버가 계정을 지웠다. 같은 카카오로 다시 로그인하면 새 사용자 id 다.
        fakeAuth.userId = _newUser;
        current = statusJson(
          consentState: 'none',
          fingerprint: _fingerprint(_newUser),
        );
        final exp = now.add(const Duration(hours: 1));
        expect(
          await auth.offerAuthenticationTokens({
            'access_token': 'acc-new',
            'refresh_token': 'ref-new',
            'token_type': 'bearer',
            'expires_in': 3600,
            'expires_at': exp.millisecondsSinceEpoch ~/ 1000,
            'user': {'id': _newUser},
          }),
          CommunityLinkOutcome.confirmRequired,
        );
        // M-b: 같은 회원번호면 "계정이 바뀌어요" 경고가 없다.
        expect(auth.state.value.candidate!.isDifferentAccount, isFalse);
        expect(await auth.confirmCandidate(), isTrue);
        expect(await auth.sessionFingerprint(), _fingerprint(_newUser));

        // M-c: 철회 대기가 남아 "철회 중인 계정으로 다시 로그인" 안내에 갇히지 않는다.
        final asked = await settle(gate, (s) => s.state == 'consent_required');
        expect(asked.state, 'consent_required');
        expect(await CommunityReset.pending(store), isNull);
        expect(gate.revokeAccountMismatch, isFalse);
        expect(auth.state.value.phase, CommunityAccountPhase.connected);
        expect(
          server.requests.where((r) => r.url.path.endsWith('/consent-revoke')),
          isEmpty,
        );

        // M-a: 재동의 전 알림 백그라운드 확인이 "다른 계정 자료"로 막지 않는다.
        final ctx = await store.context();
        expect(ctx!['state'], 'inactive');
        if (withdrawalPending) {
          // 철회 마무리가 문맥을 지운 뒤 게이트가 남긴 빈 비활성 줄: 지문·공식 계정 기록이 없다.
          expect(ctx['contributor_fingerprint'], isNull);
          expect(ctx['dataset_key'], isNull);
        } else {
          // 옛 계정 지문을 가진 비활성 문맥이 남아 있다.
          expect(ctx['contributor_fingerprint'], _fingerprint(_deletedUser));
        }
        final prefs = await SharedPreferences.getInstance();
        String? failure;
        await verifyNotificationAccess(
          store: store,
          prefs: prefs,
          readBinding: () async {
            failure = null;
            return AccessBinding.current(
              store,
              prefs,
              auth: auth,
              namespace: 'test-namespace',
              onBlocked: (reason) => failure = reason,
            );
          },
          bindingFailure: () => failure,
          refresh: (_) async => HeadlessGate.needsForeground,
          action: (_) async {},
        );
        expect(failure, isNull);
        // 남는 사유는 "다시 동의해 주세요"뿐이다(다른 계정·다른 공식 계정 차단이 아니다).
        expect(
          await AccessEvidence(store, prefs).rejection(),
          'consent_required',
        );
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(gate.state.state, isNot('db_owner_mismatch'));

        // 3. 새 계정으로 다시 동의.
        current = statusJson(fingerprint: _fingerprint(_newUser));
        (current['consent'] as Map)['grant_id'] = 'grant-new';
        final ok = await settle(gate, (s) => s.canEnter);
        expect(ok.canEnter, isTrue);
        final active = (await store.activeContext())!;
        expect(active['contributor_fingerprint'], _fingerprint(_newUser));
        expect(gate.lastStatus!.consentGrantId, 'grant-new');

        // 4. 새 동의로 전체 다시 올림. 수집기는 가짜다(개인 DB 를 읽기만 한다).
        final scope = ShareUploadScope(
          projectNamespace: 'test-namespace',
          ownerId: _newUser,
          datasetKey: active['dataset_key'] as String,
          localDatasetId: await store.localDatasetId(),
          consentGrantId: 'grant-new',
        );
        final jobs = ShareFullSyncJobs(db: store.db, write: store.transaction);
        var collected = 0;
        final failures = <Object>[];
        final uploads = PersistentShareUploadService(
          jobs: jobs,
          sharing: SharingStatusService(
            serverCheck: () async => SharingServerDecision.allowed,
          ),
          currentScope: () async => scope,
          collect: (attempt, shouldContinue) async {
            collected = await _reportCount();
            return const ShareCollectionOutcome(complete: true);
          },
          progress: (s, job) =>
              readShareJobProgress(db: store.db, scope: s, job: job),
          scheduleExistingWake: (_, _) async {},
          reportFailure: (error, _) => failures.add(error),
        );
        await uploads.startOrResume(
          scope,
          reason: ShareUploadStartReason.consentGranted,
        );
        await uploads.idle();
        final progress = (await uploads.readProgress(scope))!;
        expect(progress.collectionComplete, isTrue);
        expect(failures, isEmpty);
        expect(collected, 3, reason: '전체 다시 올림이 모든 신고를 본다');

        // 개인 자료는 지워지지 않았고 주인도 그대로다.
        expect(await _reportCount(), 3);
        expect(await LocalDbService.dbOwner(), _member);
        expect(gate.state.state, isNot('db_owner_mismatch'));
      },
    );
  }

  // ── 후속(설계 REVOKE-PURGE-ASYNC v2): 서버가 계정을 바로 지우지 않고 "지우는 중"으로 막아 둔다 ──
  group('account being deleted (server responses)', () {
    // community-account 가짜: 막힌 토큰에 401 auth_required(옛 세션이 지워짐) 또는
    // 403 kakao_required(카카오 identity 없는 경합 세션)를 준다. 나머지는 FakeAccountServer.
    final unauthenticated = <String>{};
    final noKakao = <String>{};
    // 신호 함수(D290) 가짜. 기본은 아직 배포되지 않은 서버(404 = 답 없음)다.
    final unlinkAsks = <http.Request>[];
    var unlinkAnswer = http.Response('not found', 404);
    setUp(() {
      unauthenticated.clear();
      noKakao.clear();
      unlinkAsks.clear();
      unlinkAnswer = http.Response('not found', 404);
    });
    CommunityAccountClient account() => CommunityAccountClient(
      supabaseUrl: 'https://proj.supabase.test',
      publishableKey: 'sb_publishable_test',
      client: MockClient((req) async {
        if (req.url.path.endsWith('/community-kakao-unlink-check')) {
          unlinkAsks.add(req);
          return unlinkAnswer;
        }
        if (req.url.path.endsWith('/binding-check')) {
          return http.Response('{"protocol":2,"state":"mine"}', 200);
        }
        final bearer = (req.headers['Authorization'] ?? '').replaceFirst(
          'Bearer ',
          '',
        );
        if (unauthenticated.contains(bearer)) {
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'error': {
                  'code': 'auth_required',
                  'message': '커뮤니티에 로그인해 주세요.',
                },
              }),
            ),
            401,
          );
        }
        if (noKakao.contains(bearer)) {
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'error': {
                  'code': 'kakao_required',
                  'message': '카카오로 연결한 커뮤니티 계정이 필요합니다.',
                },
              }),
            ),
            403,
          );
        }
        final copy = http.Request(req.method, req.url)
          ..headers.addAll(req.headers)
          ..bodyBytes = req.bodyBytes;
        return http.Response.fromStream(await server.client.send(copy));
      }),
    );
    CommunityGate gateWith(
      CommunityAccountClient client, {
      bool disposeAtEnd = true,
    }) {
      final gate = CommunityGate(
        config: testAuthConfig(),
        auth: auth,
        store: store,
        accountClient: client,
        configStatus: () => 'ok',
        appMode: () => 'standalone',
        officialAccountId: () async => 'official',
      );
      if (disposeAtEnd) addTearDown(gate.dispose);
      return gate;
    }

    Map<String, Object?> tokens(String access) => {
      'access_token': access,
      'refresh_token': 'ref-$access',
      'token_type': 'bearer',
      'expires_in': 3600,
      'expires_at':
          now.add(const Duration(hours: 1)).millisecondsSinceEpoch ~/ 1000,
      'user': {'id': fakeAuth.userId},
    };

    test(
      'old token refused (401) while deleting: one real refresh, then "log in again"',
      () async {
        final gate = gateWith(account());
        expect((await gate.refreshNow()).canEnter, isTrue);
        // 끊기: 옛 세션 삭제. 이 폰의 access token 은 아직 만료 전이다.
        unauthenticated.add('acc-deleted');
        final state = await settle(
          gate,
          (s) => auth.state.value.phase == CommunityAccountPhase.reauthRequired,
        );
        expect(
          auth.state.value.phase,
          CommunityAccountPhase.reauthRequired,
          reason: 'the session must not keep looking connected',
        );
        expect(state.state, 'kakao_reauth_required');
        expect(fakeAuth.refreshCalls, 1, reason: 'one real refresh');
        // 끝없는 재시도 없음: 다시 확인해도 갱신 요청은 더 나가지 않는다.
        gate.invalidate('poll');
        expect((await gate.refreshNow()).state, 'kakao_reauth_required');
        expect(fakeAuth.refreshCalls, 1);
        expect(await LocalDbService.dbOwner(), _member);
        expect(await _reportCount(), 3);
      },
    );

    test('a token refused once but renewed is used (no login asked)', () async {
      // 토큰만 거절되고 세션은 살아 있는 경우: 갱신된 토큰으로 한 번 더 묻는다.
      fakeAuth.refreshOk = true;
      final gate = gateWith(account());
      unauthenticated.add('acc-deleted');
      expect((await gate.refreshNow()).canEnter, isTrue);
      expect(auth.state.value.phase, CommunityAccountPhase.connected);
      expect(fakeAuth.refreshCalls, 1);
    });

    test(
      'race: login lands on the old account without Kakao, then the session is swept;'
      ' the next login is the new account',
      () async {
        final gate = gateWith(account());
        expect((await gate.refreshNow()).canEnter, isTrue);
        // 끊는 순간과 겹친 로그인: 옛 사용자 id, 카카오 identity 없음.
        fakeAuth.kakaoIdentity = false;
        noKakao.add('acc-race');
        expect(
          await auth.offerAuthenticationTokens(tokens('acc-race')),
          CommunityLinkOutcome.confirmRequired,
        );
        final race = auth.state.value.candidate!;
        expect(race.kakaoId, isNull);
        expect(race.isDifferentAccount, isFalse, reason: 'same old user id');
        // 전역 확인 창으로 확정된 경우를 따라간다.
        expect(await auth.confirmCandidate(), isTrue);
        final blocked = await settle(gate, (s) => s.state == 'kakao_required');
        expect(blocked.state, 'kakao_required');
        expect(blocked.canEnter, isFalse);
        // 백그라운드 확인: 회원번호를 모르면 묶음도 차단 사유도 없다.
        String? failure;
        final prefs = await SharedPreferences.getInstance();
        expect(
          await AccessBinding.current(
            store,
            prefs,
            auth: auth,
            namespace: 'test-namespace',
            onBlocked: (r) => failure = r,
          ),
          isNull,
        );
        expect(failure, isNull);
        // 정리 작업이 경합 세션을 지운다(최대 1분): 그 토큰은 401, refresh 는 400.
        noKakao.remove('acc-race');
        unauthenticated.add('acc-race');
        await settle(
          gate,
          (s) => auth.state.value.phase == CommunityAccountPhase.reauthRequired,
        );
        expect(auth.state.value.phase, CommunityAccountPhase.reauthRequired);
        expect(gate.state.state, 'kakao_reauth_required');
        // 다시 로그인: 새 사용자 id, 같은 회원번호.
        fakeAuth
          ..userId = _newUser
          ..kakaoIdentity = true;
        current = statusJson(
          consentState: 'none',
          fingerprint: _fingerprint(_newUser),
        );
        expect(
          await auth.offerAuthenticationTokens(tokens('acc-new')),
          CommunityLinkOutcome.confirmRequired,
        );
        // 경합 세션은 회원번호를 몰랐으므로 "같은 사람"으로 보지 않는다(완화 범위 그대로): 경고가 뜬다.
        expect(auth.state.value.candidate!.isDifferentAccount, isTrue);
        expect(await auth.confirmCandidate(), isTrue);
        final asked = await settle(gate, (s) => s.state == 'consent_required');
        expect(asked.state, 'consent_required');
        current = statusJson(fingerprint: _fingerprint(_newUser));
        expect((await settle(gate, (s) => s.canEnter)).canEnter, isTrue);
        expect(
          (await store.activeContext())!['contributor_fingerprint'],
          _fingerprint(_newUser),
        );
        expect(await AccessEvidence(store, prefs).rejection(), isNull);
        expect(await _reportCount(), 3);
        expect(await LocalDbService.dbOwner(), _member);
      },
    );

    // 서버 7-5 실측: 경합 세션의 community-account 응답은 401 auth_required 다(동의·연결 등록도 거절).
    // 정리 전 그 세션의 refresh 응답은 실측이 없어 두 경우를 모두 본다.
    for (final beforeSweep in ['refresh_token_not_found', 'user_banned']) {
      test('race measured as 401 (refresh before the sweep: $beforeSweep):'
          ' log in again → new account → consent', () async {
        final gate = gateWith(account());
        expect((await gate.refreshNow()).canEnter, isTrue);
        fakeAuth
          ..kakaoIdentity = false
          ..refreshError = beforeSweep;
        unauthenticated.add('acc-race');
        expect(
          await auth.offerAuthenticationTokens(tokens('acc-race')),
          CommunityLinkOutcome.confirmRequired,
        );
        expect(auth.state.value.candidate!.kakaoId, isNull);
        expect(await auth.confirmCandidate(), isTrue);
        final blocked = await settle(
          gate,
          (s) => s.state == 'kakao_reauth_required',
        );
        expect(blocked.state, 'kakao_reauth_required');
        expect(blocked.canEnter, isFalse);
        expect(
          auth.state.value.phase,
          beforeSweep == 'refresh_token_not_found'
              ? CommunityAccountPhase.reauthRequired
              : CommunityAccountPhase.connected,
          reason: 'a banned-but-alive session is not "log in again" yet',
        );
        // 정리 작업이 경합 세션을 지운다.
        fakeAuth.refreshError = 'refresh_token_not_found';
        gate.invalidate('poll');
        await settle(
          gate,
          (s) => auth.state.value.phase == CommunityAccountPhase.reauthRequired,
        );
        expect(auth.state.value.phase, CommunityAccountPhase.reauthRequired);
        expect(gate.state.state, 'kakao_reauth_required');
        // 다시 로그인: 새 사용자 id, 같은 회원번호 → 동의 → 통과.
        fakeAuth
          ..userId = _newUser
          ..kakaoIdentity = true;
        current = statusJson(
          consentState: 'none',
          fingerprint: _fingerprint(_newUser),
        );
        expect(
          await auth.offerAuthenticationTokens(tokens('acc-new')),
          CommunityLinkOutcome.confirmRequired,
        );
        expect(auth.state.value.candidate!.isDifferentAccount, isTrue);
        expect(await auth.confirmCandidate(), isTrue);
        expect(
          (await settle(gate, (s) => s.state == 'consent_required')).state,
          'consent_required',
        );
        current = statusJson(fingerprint: _fingerprint(_newUser));
        expect((await settle(gate, (s) => s.canEnter)).canEnter, isTrue);
        expect(
          (await store.activeContext())!['contributor_fingerprint'],
          _fingerprint(_newUser),
        );
        expect(await _reportCount(), 3);
        expect(await LocalDbService.dbOwner(), _member);
      });
    }

    test('background check between the new login and the context switch:'
        ' reopening the app clears it', () async {
      // 앱이 공유 중이던 옛 계정으로 닫힘(문맥 활성).
      final first = gateWith(account(), disposeAtEnd: false);
      expect((await first.refreshNow()).canEnter, isTrue);
      first.dispose();
      // 게이트가 문맥을 비활성으로 바꾸기 전에 새 로그인이 저장되고 백그라운드 확인이 돈다.
      fakeAuth.userId = _newUser;
      expect(
        await auth.offerAuthenticationTokens(tokens('acc-new')),
        CommunityLinkOutcome.confirmRequired,
      );
      expect(await auth.confirmCandidate(), isTrue);
      expect((await store.context())!['state'], 'active');
      final prefs = await SharedPreferences.getInstance();
      String? failure;
      await verifyNotificationAccess(
        store: store,
        prefs: prefs,
        readBinding: () async {
          failure = null;
          return AccessBinding.current(
            store,
            prefs,
            auth: auth,
            namespace: 'test-namespace',
            onBlocked: (r) => failure = r,
          );
        },
        bindingFailure: () => failure,
        refresh: (_) async => HeadlessGate.needsForeground,
        action: (_) async {},
      );
      expect(
        await AccessEvidence(store, prefs).rejection(),
        'db_owner_mismatch',
        reason: 'the race is reproduced',
      );
      // 앱을 다시 연다.
      current = statusJson(
        consentState: 'none',
        fingerprint: _fingerprint(_newUser),
      );
      final reopened = gateWith(account());
      final asked = await settle(
        reopened,
        (s) => s.state == 'consent_required',
      );
      expect(asked.state, 'consent_required');
      expect(reopened.state.state, isNot('db_owner_mismatch'));
      current = statusJson(fingerprint: _fingerprint(_newUser));
      expect((await settle(reopened, (s) => s.canEnter)).canEnter, isTrue);
      expect(
        await AccessEvidence(store, prefs).rejection(),
        isNull,
        reason: 'the stored denial is cleared by the next real check',
      );
      expect(await _reportCount(), 3);
      expect(await LocalDbService.dbOwner(), _member);
    });

    testWidgets(
      'sharing screen: a refused token turns the consent step into the login step',
      (tester) async {
        final client = account();
        unauthenticated.add('acc-deleted');
        final gate = _RecheckGate(auth, client);
        addTearDown(gate.dispose);
        expect(auth.state.value.phase, CommunityAccountPhase.connected);
        await tester.pumpWidget(
          MaterialApp(
            home: SharingSetupScreen(
              gate: gate,
              auth: auth,
              accountClient: client,
              store: store,
              dbOwner: () async => _member,
              officialUsername: 'official-fixture',
            ),
          ),
        );
        for (
          var i = 0;
          i < 200 &&
              find.byKey(const Key('sharingSetupLogin')).evaluate().isEmpty;
          i++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump();
        }
        // 화면이 한 번 묻고, 세션이 바뀌면 게이트 자신도 한 번 더 확인한다(_onAuthChanged).
        expect(gate.rechecks, greaterThanOrEqualTo(1));
        expect(fakeAuth.refreshCalls, 1, reason: 'one real refresh, no loop');
        expect(auth.state.value.phase, CommunityAccountPhase.reauthRequired);
        expect(
          find.byKey(const Key('sharingSetupLogin')),
          findsOneWidget,
          reason: 'the Kakao login button is on screen',
        );
        expect(find.byKey(const Key('sharingSetupConsent')), findsNothing);
      },
    );

    for (final (label, refused) in [
      ('403 kakao_required', 'noKakao'),
      ('401 while the session still looks connected', 'unauthenticated'),
    ]) {
      testWidgets(
        'sharing screen consent step: $label can retry without retiring the session',
        (tester) async {
          final client = account();
          (refused == 'noKakao' ? noKakao : unauthenticated).add('acc-deleted');
          // 401 경우: 세션은 살아 있고 사용자만 막혀 refresh 가 "다시 로그인"이 아니다.
          fakeAuth.refreshError = 'user_banned';
          final gate = _RecheckGate(auth, client);
          addTearDown(gate.dispose);
          await tester.pumpWidget(
            MaterialApp(
              home: SharingSetupScreen(
                gate: gate,
                auth: auth,
                accountClient: client,
                store: store,
                dbOwner: () async => _member,
                officialUsername: 'official-fixture',
              ),
            ),
          );
          final button = find.byKey(const Key('sharingSetupConsentLogin'));
          for (var i = 0; i < 200 && button.evaluate().isEmpty; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 10)),
            );
            await tester.pump();
          }
          expect(auth.state.value.phase, CommunityAccountPhase.connected);
          expect(find.text('카카오 로그인이 필요해요. 다시 로그인해 주세요.'), findsOneWidget);
          expect(button, findsOneWidget);
          expect(
            find.descendant(of: button, matching: find.text('공유 설정 계속하기')),
            findsOneWidget,
          );
          final refreshes = fakeAuth.refreshCalls;
          await tester.tap(button);
          final waitNotice = find.textContaining('공유 서버에 연결하지 못했어요.');
          for (var i = 0; i < 100 && waitNotice.evaluate().isEmpty; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 10)),
            );
            await tester.pump();
          }
          expect(fakeAuth.refreshCalls, refreshes + 1);
          expect(waitNotice, findsOneWidget);
          expect(auth.state.value.phase, CommunityAccountPhase.connected);
          expect(find.text('카카오계정 직접 입력'), findsNothing);
        },
      );
    }

    // ── 후속 3 ──
    // D290: 서버가 연결 끊기·탈퇴로 지워짐(지우는 중)을 확실히 알렸을 때만 공유를 끈다.
    // 신호 함수(가짜)가 "예"라고 답하면 게이트가 묻고 적용한다. 흐름별 시험은
    // kakao_unlink_signal_test.dart, 여기서는 그 뒤 새 설치처럼 다시 공유되는지를 본다.
    for (final pendingWithdrawal in [false, true]) {
      test(
        'confirmed unlink turns sharing off (pending withdrawal: $pendingWithdrawal);'
        ' sharing again from the map tab starts like a new install',
        () async {
          final client = account();
          unlinkAnswer = http.Response('{"protocol":1,"unlinked":true}', 200);
          final gate = gateWith(client);
          expect((await gate.refreshNow()).canEnter, isTrue);
          if (pendingWithdrawal) {
            await gate.recordLocalRevocation(client: client);
            CommunityReset.pauseForegroundRetry();
            expect(await CommunityReset.pending(store), isNotNull);
          }
          final prefs = await SharedPreferences.getInstance();
          await UserActionNotifier.setAccessAction(
            UserActionNotifier.reasonCommunityLogin,
          );
          expect(
            prefs.getString(UserActionNotifier.prefsGateAction),
            isNotNull,
          );
          unauthenticated.add('acc-deleted');

          // 서버가 옛 토큰을 거절 → 갱신 invalid grant → 게이트가 묻고("예") 적용한다.
          await auth.getAccessTokenResult(rejected: 'acc-deleted');
          await settle(
            gate,
            (_) => auth.state.value.phase == CommunityAccountPhase.disconnected,
          );
          expect(unlinkAsks.length, 1);
          expect(
            unlinkAsks.single.headers['Authorization'],
            'Bearer acc-deleted',
          );

          expect(auth.state.value.phase, CommunityAccountPhase.disconnected);
          await prefs.reload();
          expect(prefs.getBool(AppPrefsKeys.sharingSelected), isNull);
          expect(prefs.getBool(AppPrefsKeys.sharingHadValidConsent), isNull);
          expect(
            prefs.getString(UserActionNotifier.prefsGateAction),
            isNull,
            reason: 'the "log in again" notice is gone',
          );
          expect(await CommunityReset.pending(store), isNull);
          expect(await store.activeContext(), isNull);
          // 새 설치와 같은 상태: 세션 없음 → kakao_required, 공유 판정은 "묻지 않음".
          expect(gate.state.state, 'kakao_required');
          expect(await gate.mayQuerySharingResult(), MayQueryResult.no);
          // 지도 탭 버튼 전까지 서버에 묻지 않는다.
          final accountCalls = server.requests.length;
          final authCalls = fakeAuth.requests.length;
          gate.invalidate('poll');
          expect((await gate.refreshNow()).state, 'kakao_required');
          expect(server.requests.length, accountCalls);
          expect(fakeAuth.requests.length, authCalls);
          expect(await _reportCount(), 3);
          expect(await LocalDbService.dbOwner(), _member);

          // 지도 탭에서 다시 공유: 로그인(같은 카카오, 새 계정) → 선택 → 동의 → 전체 올림.
          fakeAuth.userId = _newUser;
          expect(
            await auth.offerAuthenticationTokens(tokens('acc-new')),
            CommunityLinkOutcome.confirmRequired,
          );
          expect(
            auth.state.value.candidate!.isDifferentAccount,
            isFalse,
            reason: 'no old session is left to compare with',
          );
          expect(await auth.confirmCandidate(), isTrue);
          await SharingStatusService().markSharingSelected();
          current = statusJson(
            consentState: 'none',
            fingerprint: _fingerprint(_newUser),
          );
          expect(
            (await settle(gate, (s) => s.state == 'consent_required')).state,
            'consent_required',
          );
          current = statusJson(fingerprint: _fingerprint(_newUser));
          (current['consent'] as Map)['grant_id'] = 'grant-new';
          expect((await settle(gate, (s) => s.canEnter)).canEnter, isTrue);
          final active = (await store.activeContext())!;
          expect(active['contributor_fingerprint'], _fingerprint(_newUser));
          final scope = ShareUploadScope(
            projectNamespace: 'test-namespace',
            ownerId: _newUser,
            datasetKey: active['dataset_key'] as String,
            localDatasetId: await store.localDatasetId(),
            consentGrantId: 'grant-new',
          );
          final jobs = ShareFullSyncJobs(
            db: store.db,
            write: store.transaction,
          );
          expect(
            await jobs.read(scope),
            isNull,
            reason: 'nothing carried over',
          );
          final job = await jobs.request(
            scope,
            ShareUploadStartReason.consentGranted,
          );
          expect(job!['generation'], 0);
          expect(job['collection_complete'], false);
          expect(await _reportCount(), 3);
          expect(await LocalDbService.dbOwner(), _member);
        },
      );
    }

    // D292-1: 설정 카드의 철회 진행 줄.
    testWidgets(
      'settings card: pending withdrawal line depends on the Kakao login,'
      ' and the card goes away once a new login finishes it',
      (tester) async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
              const MethodChannel('com.fentanest.mysafetyreport/permissions'),
              (call) async => 'test-device',
            );
        const waiting = '공유를 끊는 중이에요. 서버에서 확인되면 끝나요. 앱은 계속 쓸 수 있어요.';
        const lost = '카카오 로그인이 끊겨 공유 끊기를 마치지 못했어요. 지도 탭에서 카카오로 다시 로그인하면 끝나요.';
        final client = account();
        late CommunityGate gate;
        await tester.runAsync(() async {
          gate = gateWith(client);
          expect((await gate.refreshNow()).canEnter, isTrue);
          await gate.recordLocalRevocation(client: client);
          CommunityReset.pauseForegroundRetry();
        });
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: CommunityAccountCard(
                  service: auth,
                  gate: gate,
                  accountClient: client,
                ),
              ),
            ),
          ),
        );
        Future<void> settleUi() async {
          for (var i = 0; i < 20; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 10)),
            );
            await tester.pump();
          }
        }

        await settleUi();
        // 로그인이 살아 있는 대기: 지금 문구.
        expect(gate.state.state, 'revoke_pending');
        expect(auth.state.value.phase, CommunityAccountPhase.connected);
        expect(find.text(waiting), findsOneWidget);
        expect(find.text(lost), findsNothing);

        // 카카오 끊기로 계정이 지워짐: 옛 토큰 401 → 진짜 갱신 400 → 다시 로그인 상태.
        await tester.runAsync(() async {
          unauthenticated.add('acc-deleted');
          expect(
            (await auth.getAccessTokenResult(rejected: 'acc-deleted')).status,
            CommunityTokenStatus.reauthRequired,
          );
          await gate.refreshNow();
        });
        await settleUi();
        expect(auth.state.value.phase, CommunityAccountPhase.reauthRequired);
        expect(gate.state.state, 'revoke_pending');
        expect(find.text(lost), findsOneWidget);
        expect(find.text(waiting), findsNothing);

        // 같은 카카오로 다시 로그인(새 계정) → 철회가 끝나고 카드가 사라진다.
        await tester.runAsync(() async {
          fakeAuth.userId = _newUser;
          current = statusJson(
            consentState: 'none',
            fingerprint: _fingerprint(_newUser),
          );
          expect(
            await auth.offerAuthenticationTokens(tokens('acc-new')),
            CommunityLinkOutcome.confirmRequired,
          );
          expect(await auth.confirmCandidate(), isTrue);
          expect(
            (await settle(gate, (s) => s.state == 'consent_required')).state,
            'consent_required',
          );
          expect(await CommunityReset.pending(store), isNull);
        });
        await settleUi();
        expect(find.text(lost), findsNothing);
        expect(find.text(waiting), findsNothing);
        expect(
          find.byKey(const Key('communityRevokePendingLine')),
          findsNothing,
        );
      },
    );
  });
}
