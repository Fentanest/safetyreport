import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/auth/shared_scope_assessment.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/screens/sharing_setup_screen.dart';
import 'package:safetyreport/screens/setup_screen.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/local_owner/direct_kakao_owner.dart';
import 'package:safetyreport/services/local_owner/local_owner_identity.dart';
import 'package:safetyreport/services/official_ios_transport.dart';
import 'package:safetyreport/services/official_session.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/auth_protocol_adapter.dart';
import '../support/kakao_owner.dart';
import '../support/legacy_unshared_owner_change.dart';
import 'fake_account.dart';

const _a = testKakaoId;
const _b = '910022';
const _official = 'fixture-official';
const _revision = '337fb236-707c-421d-83d8-70dc668d0ab6';
const _hint = '이 안전신문고 아이디에 이미 연결한 카카오 계정이 있어요. 그 계정으로 로그인해 주세요.';
const _wrong = '방금 로그인한 계정은 이 아이디에 연결한 계정과 달라요.';
const _localMismatch = '지금 로그인한 카카오 계정은 이 휴대폰에 연결된 계정과 달라요.';
const _unsupportedProtocol = {'error': {'code': 'unsupported_protocol'}};

http.Response _json(Object body, [int status = 200]) =>
    http.Response.bytes(utf8.encode(jsonEncode(body)), status);

Future<void> _until(WidgetTester tester, Finder finder) async {
  final elapsed = Stopwatch()..start();
  while (finder.evaluate().isEmpty &&
      elapsed.elapsed < const Duration(seconds: 15)) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump(const Duration(milliseconds: 60));
  }
  expect(
    finder,
    findsOneWidget,
    reason: tester
        .widgetList<Text>(find.byType(Text))
        .map((text) => text.data)
        .join(' / '),
  );
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await _until(tester, finder);
  await tester.ensureVisible(finder);
  await tester.pump(const Duration(milliseconds: 350));
  bool enabled() {
    if (finder.hitTestable().evaluate().isEmpty) return false;
    final widget = tester.widget(finder);
    if (widget is CheckboxListTile) return widget.onChanged != null;
    if (widget is ButtonStyleButton) return widget.onPressed != null;
    final parent = find.ancestor(
      of: finder,
      matching: find.byWidgetPredicate((widget) => widget is ButtonStyleButton),
    );
    return parent.evaluate().isEmpty ||
        tester.widget<ButtonStyleButton>(parent.first).onPressed != null;
  }

  final elapsed = Stopwatch()..start();
  while (!enabled() && elapsed.elapsed < const Duration(seconds: 10)) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump(const Duration(milliseconds: 60));
  }
  expect(enabled(), true, reason: 'button is ready for a real tap');
  await tester.tap(finder.hitTestable());
  await tester.pump();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfiNoIsolate;
  late Directory dir;
  late CommunityStore store;
  late FakeAccountServer server;
  late CommunityAuthService auth;
  late CommunityGate gate;
  late DirectKakaoOwner local;
  late FakeDirectKakaoBackend backend;
  late List<String> retired;
  late List<ShareUploadScope> starts;
  late int bReads;
  late bool changeDuringConfirmation;
  late bool wrongBinding;
  late bool malformed;
  late bool wrongDirectMember;
  late bool useExistingConsent;

  setUp(() async {
    installAuthProtocolAdapter();
    dir = await Directory.systemTemp.createTemp('sharing-bind-');
    await databaseFactory.setDatabasesPath(dir.path);
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.standaloneUsername: _official,
      AppPrefsKeys.officialSessionEpoch: 'fixture-epoch',
    });
    FlutterSecureStorage.setMockInitialValues({
      StandaloneAuthService.sessionStorageKey: const OfficialSession(
        token: 'fixture-value',
        username: _official,
        epoch: 'fixture-epoch',
        cookies: {'JSESSIONID': 'fixture-value'},
      ).encode(),
    });
    store = await CommunityStore.open(scopeRoot: '${dir.path}/scope');
    await store.setMeta('local_dataset_id', 'fixture-dataset');
    backend = FakeDirectKakaoBackend();
    local = DirectKakaoOwner(backend: backend, nativeAppKey: 'fixture-key');
    final verified =
        await local.verify(interaction: acceptTestOwner, current: () => true)
            as LocalOwnerVerified;
    expect(await local.accept(verified, current: () async => true), true);
    expect(await LocalDbService.adoptOwnerIfEmpty(_a), 'ok');
    await (await LocalDbService.db).insert('reports', {
      'ID': 'fixture-report',
      '신고명': '시험 신고',
      'category': 'traffic',
    });
    bReads = 0;
    changeDuringConfirmation = false;
    wrongBinding = false;
    malformed = false;
    wrongDirectMember = false;
    useExistingConsent = false;
    retired = [];
    starts = [];

    Map<String, Object?> status() =>
        statusJson(
            fingerprint: sha256
                .convert(
                  utf8.encode(
                    'sr-community-account|v1|fixture-${backend.memberId}',
                  ),
                )
                .toString()
                .substring(0, 32),
            consentState: useExistingConsent || server.count('/consent') > 0
                ? 'active'
                : 'none',
          )
          ..['official_account'] = {
            'dataset_key': datasetKeyForOfficialId(_official),
          }
          ..['active_writer'] =
              server.conflictUnlessTakeover &&
                  !server.registerTakeovers.contains(true)
              ? {'target_token': takeoverFixtureTarget}
              : null
          ..['connection'] = server.registerTakeovers.contains(true)
              ? {
                  'connection_id': 'conn-1',
                  'writer_epoch': 3,
                  'status': 'active',
                  'bound_to_current_session': true,
                }
              : null;

    server = FakeAccountServer(status: status);
    server.onBindingCheck = (request) {
      final bearer = request.headers['authorization'];
      final body = jsonDecode(request.body) as Map;
      expect(body['protocol'], 2);
      expect(body['dataset_key'], datasetKeyForOfficialId(_official));
      if (body.containsKey('expected_binding_revision')) {
        expect(bearer?.endsWith(_b), isTrue);
        expect(body['expected_binding_revision'], _revision);
        expect(body.length, 3);
        bReads++;
        return _json({
          'protocol': 2,
          'state': wrongBinding
              ? 'wrong_account'
              : changeDuringConfirmation && bReads == 2
              ? 'binding_changed'
              : 'confirmed',
        });
      }
      expect(body.length, 2);
      if (malformed) return _json({'protocol': 2});
      if (bearer?.endsWith(_b) == true) {
        return _json({'protocol': 2, 'state': 'mine'});
      }
      return _json({
        'protocol': 2,
        'state': 'other',
        'binding_revision': _revision,
        'hint': {'email_masked': 'moc***@e***.invalid'},
      });
    };
    final retiredHere = retired;
    final backendHere = backend;
    auth = CommunityAuthService(
      config: testAuthConfig(),
      launcher: (_) async => fail('unexpected external browser'),
      client: MockClient((request) async {
        final path = request.url.path;
        if (path.endsWith('/token')) {
          expect(request.url.queryParameters['grant_type'], 'id_token');
          return _json({
            'access_token': 'fixture-${backendHere.memberId}',
            'refresh_token': 'fixture-refresh-${backendHere.memberId}',
            'expires_in': 3600,
          });
        }
        final member = request.headers['authorization']!.split('-').last;
        if (path.endsWith('/logout')) {
          retiredHere.add(member);
          return http.Response('', 204);
        }
        expect(path, '/auth/v1/user');
        return _json({
          'id': 'fixture-$member',
          'identities': [
            {
              'provider': 'kakao',
              'identity_data': {'sub': wrongDirectMember ? _b : member},
            },
          ],
        });
      }),
    );
    gate = CommunityGate(
      config: testAuthConfig(),
      auth: auth,
      store: store,
      configStatus: () => 'ok',
      appMode: () => 'standalone',
      officialAccountId: () async => _official,
      deviceLabel: () => 'fixture-phone',
      platformName: () => 'android',
      accountClient: server.accountClient(),
      takeoverProofForTest: fakeTakeoverProof,
    );
    SharingScope.install(SharingStatusService(store: store));
  });

  tearDown(() async {
    gate.dispose();
    await gate.idleForTest();
    SharingScope.resetForTest();
    clearAuthProtocolAdapter();
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
    server.client.close();
  });

  Widget app() => MaterialApp(
    home: SharingSetupScreen(
      gate: gate,
      auth: auth,
      store: store,
      officialUsername: _official,
      localOwner: local,
      proofBuilder: (_) async => 'fixture-device-proof',
      recordConsent: (_) async {},
      starter: (scope, {required reason}) async {
        starts.add(scope);
        return ShareUploadProgress(
          scope: scope,
          phase: ShareUploadPhase.collecting,
          checkedReports: 0,
          pendingReports: 0,
          completedReports: 0,
          collectionComplete: false,
          updatedAt: DateTime.now(),
        );
      },
    ),
  );

  Future<void> begin(WidgetTester tester) async {
    await tester.pumpWidget(app());
    await _tap(tester, find.byKey(const Key('sharingSetupLogin')));
  }

  Future<void> chooseB(WidgetTester tester) async {
    await _until(tester, find.text('연결한 계정으로 로그인'));
    expect(find.text(_hint), findsOneWidget);
    expect(find.textContaining('닉네임'), findsNothing);
    expect(find.text('이메일 moc***@e***.invalid'), findsOneWidget);
    expect(server.count('/status'), 0);
    expect(server.count('/consent'), 0);
    expect(server.count('/connections'), 0);
    backend.memberId = int.parse(_b);
    await _tap(tester, find.text('연결한 계정으로 로그인'));
    await _tap(tester, find.text('카카오계정 직접 입력'));
  }

  Future<void> checkA(WidgetTester tester) async {
    expect(await tester.runAsync(LocalDbService.dbOwner), _a);
    expect(await local.currentKakaoId(), _a);
    expect(await auth.sessionKakaoId(), isNull);
    expect(server.count('/consent'), 0);
    expect(server.count('/connections'), 0);
    expect(starts, isEmpty);
  }

  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  }

  for (final afterCapture in [false, true]) {
    testWidgets(
      afterCapture
          ? 'iOS official refresh failure during owner review preserves its notice and owner'
          : 'iOS official refresh failure during owner capture preserves its notice and owner',
      (tester) async {
        const failure = OfficialIosTransportException('network');
        var refreshes = 0;
        await seedLegacyUnsharedOwnerChange(store);
        final denial = await store.meta('access_explicit_denial_v1');
        final revision = await store.meta('access_denial_revision_v1');
        final savedContext = await store.context();
        if (afterCapture) {
          await begin(tester);
          await _until(tester, find.text('연결한 계정으로 로그인'));
        }
        final previousPlatform = debugDefaultTargetPlatformOverride;
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        StandaloneAuthService.passwordReaderOverride = () async => 'fixture';
        StandaloneAuthService.loginOverride = (username, _) async {
          expect(username, _official);
          refreshes++;
          throw failure;
        };
        try {
          await StandaloneAuthService.saveToken(
            'fixture-value',
            username: _official,
            expiresAt: DateTime.now().millisecondsSinceEpoch - 1,
            cookies: {'JSESSIONID': 'fixture-value'},
          );
          if (afterCapture) {
            await chooseB(tester);
          } else {
            await begin(tester);
          }
          await _until(tester, find.text(failure.userMessage));
          expect(refreshes, 1);
          expect(find.text('연결 계정 변경'), findsNothing);
          await checkA(tester);
          await unmount(tester);
          expect(auth.verifiedGateSession, isNull);
          await tester.runAsync(() async {
            expect(await store.meta('access_explicit_denial_v1'), denial);
            expect(await store.meta('access_denial_revision_v1'), revision);
            expect(await store.context(), savedContext);
          });
        } finally {
          StandaloneAuthService.passwordReaderOverride = null;
          StandaloneAuthService.loginOverride = null;
          debugDefaultTargetPlatformOverride = previousPlatform;
        }
      },
    );
  }

  testWidgets(
    'old unshared receipt offers B and reaches consent after changing owner',
    (tester) async {
      final receipt = await seedLegacyUnsharedOwnerChange(store);
      await begin(tester);
      await chooseB(tester);
      await _tap(tester, find.text('연결 계정 변경'));
      await _until(tester, find.byType(CheckboxListTile));
      expect(await tester.runAsync(LocalDbService.dbOwner), _b);
      expect(
        await tester.runAsync(() => store.meta(sharedScopeChangeRecordKey)),
        receipt,
      );
      expect(server.count('/consent'), 0);
      expect(server.count('/connections'), 0);
      expect(starts, isEmpty);
      await unmount(tester);
    },
  );

  testWidgets(
    'real sharing history explains the refusal and offers only later',
    (tester) async {
      await seedLegacyUnsharedOwnerChange(store);
      await store.db.update('context', {'connection_id': 'fixture-connection'});
      await begin(tester);
      await _until(tester, find.text('이미 공유한 기록이 있어 이 휴대폰의 연결 계정을 바꿀 수 없어요.'));
      expect(find.text(_hint), findsNothing);
      expect(find.text('연결한 계정으로 로그인'), findsNothing);
      expect(find.text('연결 정보 확인'), findsNothing);
      expect(find.text('나중에'), findsOneWidget);
      await checkA(tester);
      await unmount(tester);
    },
  );

  testWidgets('an unfinished rebuild can be checked again once it completes', (
    tester,
  ) async {
    await seedLegacyUnsharedOwnerChange(store);
    await store.db.update('rebuild_jobs', {'state': 'running'});
    await begin(tester);
    await _until(tester, find.text('동기화나 복원이 끝난 뒤에 연결 계정을 바꿀 수 있어요.'));
    expect(find.text('연결한 계정으로 로그인'), findsNothing);
    await tester.runAsync(
      () => store.db.update('rebuild_jobs', {'state': 'completed'}),
    );
    await _tap(tester, find.text('다시 확인'));
    await _until(tester, find.text('연결한 계정으로 로그인'));
    expect(server.count('/binding-check'), 2);
    await checkA(tester);
    await unmount(tester);
  });

  testWidgets(
    'confirmed B has one owner confirmation, then consent and an explicit writer choice',
    (tester) async {
      server.conflictUnlessTakeover = true;
      await begin(tester);
      await chooseB(tester);
      await _until(tester, find.text('연결 계정 변경'));
      expect(bReads, 1);
      await checkA(tester);
      await _tap(tester, find.text('연결 계정 변경'));
      await _until(tester, find.byType(CheckboxListTile));
      expect(bReads, 2);
      expect(await tester.runAsync(LocalDbService.dbOwner), _b);
      expect(await auth.sessionKakaoId(), isNull);
      expect(server.count('/consent'), 0);
      expect(server.count('/connections'), 0);

      await _tap(tester, find.byType(CheckboxListTile));
      await _tap(tester, find.text('최종 동의하고 공유 시작'));
      final transferDialogTitle = find.text('이 휴대폰으로 공유를 옮길까요?');
      await _until(tester, transferDialogTitle);
      expect(server.registerTakeovers, [false]);
      expect(starts, isEmpty);
      await _tap(tester, find.text('취소'));
      expect(await tester.runAsync(LocalDbService.dbOwner), _b);
      expect(starts, isEmpty);
      await tester.runAsync(() async {
        await gate.refreshNow();
        await gate.refreshNow();
      });
      expect(server.registerTakeovers, [false]);
      expect(gate.writerConflict, isNotNull);
      await _tap(tester, find.byKey(const Key('sharingRecoveryConfirm')));
      await _until(tester, transferDialogTitle);
      // 이미 확인한 충돌을 유지하고, 이전을 명시 승인하기 전에는 다시 등록하지 않는다.
      expect(server.registerTakeovers, [false]);
      expect(starts, isEmpty);
      await _tap(tester, find.text('옮기기'));
      await _until(tester, find.byKey(const Key('sharingProgress')));
      await _until(tester, find.text('신고를 확인하고 있어요'));
      expect(server.count('/consent'), 1);
      expect(server.registerTakeovers, [false, true]);
      final request = server.requests.lastWhere(
        (request) => request.url.path.endsWith('/connections'),
      );
      final takeover = jsonDecode(request.body) as Map;
      expect(takeover['protocol'], 3);
      expect(takeover['expected_writer_token'], takeoverFixtureTarget);
      expect(takeover['proof_id'], '10000000-0000-4000-8000-000000000004');
      expect(starts.length, 1);
      expect(await auth.sessionKakaoId(), _b);
      await unmount(tester);
    },
  );

  testWidgets('the recovered B reuses their existing valid consent', (
    tester,
  ) async {
    useExistingConsent = true;
    await begin(tester);
    await chooseB(tester);
    await _tap(tester, find.text('연결 계정 변경'));
    await _tap(tester, find.byKey(const Key('sharingRecoveryConfirm')));
    await _until(tester, find.byKey(const Key('sharingProgress')));
      await _until(tester, find.text('신고를 확인하고 있어요'));
    expect(server.count('/consent'), 0);
    expect(starts.length, 1);
    expect(await tester.runAsync(LocalDbService.dbOwner), _b);
    await unmount(tester);
  });

  testWidgets('owner change dialog never renders the real-name nickname', (
    tester,
  ) async {
    backend.nickname = '홍길동';
    backend.maskedEmail = 'bet***@n***.com';
    await begin(tester);
    await chooseB(tester);
    await _until(tester, find.text('연결 계정 변경'));
    expect(find.textContaining('홍길동'), findsNothing);
    expect(find.textContaining('bet***@n***.com'), findsOneWidget);
    expect(
      find.textContaining('이 휴대폰에 연결된 카카오 계정을 아래 계정으로 바꿉니다.'),
      findsOneWidget,
    );
    await unmount(tester);
  });

  testWidgets('a late registration collision rereads the binding and keeps B', (
    tester,
  ) async {
    useExistingConsent = true;
    server.registerThrows = {'code': 'official_account_taken'};
    final initialCheck = server.onBindingCheck!;
    server.onBindingCheck = (request) {
      if (server.count('/connections') != 0) {
        expect(request.headers['authorization'], endsWith(_b));
        expect((jsonDecode(request.body) as Map).length, 2);
        return _json({'protocol': 2, 'state': 'account_bound_elsewhere'});
      }
      return initialCheck(request);
    };
    await begin(tester);
    await chooseB(tester);
    await _tap(tester, find.text('연결 계정 변경'));
    await _tap(tester, find.byKey(const Key('sharingRecoveryConfirm')));
    await _until(
      tester,
      find.text('연결된 안전신문고 계정과 달라요. 연결해 둔 계정으로 로그인하거나 계정 변경을 마쳐 주세요.'),
    );
    expect(find.text('연결 정보 확인'), findsOneWidget);
    expect(server.count('/binding-check'), 4);
    expect(server.registerTakeovers, [false]);
    expect(server.count('/consent'), 0);
    expect(starts, isEmpty);
    expect(await tester.runAsync(LocalDbService.dbOwner), _b);
    expect(await local.currentKakaoId(), _b);
    await unmount(tester);
  });

  testWidgets(
    'wrong bound account is distinct from a local identity mismatch',
    (tester) async {
      wrongBinding = true;
      await begin(tester);
      await chooseB(tester);
      await _until(tester, find.text(_wrong));
      expect(find.text(_localMismatch), findsNothing);
      expect(find.text('연결 계정 변경'), findsNothing);
      expect(find.text('다시 로그인'), findsOneWidget);
      expect(retired, [_b]);
      await checkA(tester);
      await unmount(tester);
    },
  );

  testWidgets(
    'a mixed Kakao identity leaves the error and the owner unchanged',
    (tester) async {
      wrongDirectMember = true;
      await begin(tester);
      await _until(tester, find.text(_localMismatch));
      expect(find.text(_wrong), findsNothing);
      expect(server.count('/binding-check'), 0);
      expect(retired, [_a]);
      await checkA(tester);
      await unmount(tester);
    },
  );

  testWidgets('back from the owner confirmation discards only B', (
    tester,
  ) async {
    await begin(tester);
    await chooseB(tester);
    await _until(tester, find.text('연결 계정 변경'));
    await tester.binding.handlePopRoute();
    await tester.pump(const Duration(milliseconds: 350));
    await _until(tester, find.text('다시 로그인'));
    expect(find.text(_hint), findsOneWidget);
    expect(retired, [_b]);
    expect(bReads, 1);
    await checkA(tester);
    await unmount(tester);
  });

  testWidgets('a rebound dataset on the last check leaves A confirmed', (
    tester,
  ) async {
    changeDuringConfirmation = true;
    await begin(tester);
    await chooseB(tester);
    await _tap(tester, find.text('연결 계정 변경'));
    await _until(tester, find.text('로그인하는 동안 연결 정보가 바뀌었어요. 다시 확인해 주세요.'));
    expect(find.text('연결 정보 확인'), findsOneWidget);
    expect(bReads, 2);
    await checkA(tester);
    await unmount(tester);
  });

  testWidgets(
    'a blank owner is recorded only after login method and account confirmation',
    (tester) async {
      malformed = true;
      await tester.runAsync(() async {
        final db = await LocalDbService.db;
        await db.delete(
          'sync_meta',
          where: 'key = ?',
          whereArgs: [LocalDbService.kakaoMemberMetaKey],
        );
      });
      await begin(tester);
      await _tap(tester, find.text('카카오계정 직접 입력'));
      await _until(tester, find.text('이 카카오 계정을 이 휴대폰에 연결할까요?'));
      expect(await tester.runAsync(LocalDbService.dbOwner), isNull);
      expect(server.requests, isEmpty);
      await _tap(tester, find.text('이 계정 연결하기'));
      await _until(tester, find.text('연결 정보를 확인하지 못했어요. 다시 시도해 주세요.'));
      expect(await tester.runAsync(LocalDbService.dbOwner), _a);
      expect(server.count('/binding-check'), 1);
      expect(server.count('/policy'), 0);
      expect(starts, isEmpty);
      await unmount(tester);
    },
  );

  testWidgets('a quarantined blank owner keeps the existing protection', (
    tester,
  ) async {
    await tester.runAsync(() async {
      final db = await LocalDbService.db;
      await db.delete(
        'sync_meta',
        where: 'key = ?',
        whereArgs: [LocalDbService.kakaoMemberMetaKey],
      );
      await LocalDbService.quarantineUnverifiedOwner();
    });
    await begin(tester);
    await _until(tester, find.textContaining('예전 자료에 연결된 카카오 계정을 확인하지 못해'));
    expect(find.text('카카오계정 직접 입력'), findsNothing);
    expect(await tester.runAsync(LocalDbService.dbOwner), isNull);
    expect(server.requests, isEmpty);
    await unmount(tester);
  });

  testWidgets(
    'interrupted change asks for the original official login and a matching Kakao confirmation',
    (tester) async {
      LocalOwnerChange.afterCheckpoint = (point) async {
        if (point != OwnerChangeCheckpoint.sqlCommitted) return;
        await const FlutterSecureStorage().delete(
          key: StandaloneAuthService.sessionStorageKey,
        );
        throw const FileSystemException('fixture interrupted');
      };
      addTearDown(() => LocalOwnerChange.afterCheckpoint = null);
      await begin(tester);
      await chooseB(tester);
      await _tap(tester, find.text('연결 계정 변경'));
      await _until(tester, find.text('연결 계정 변경을 확인하지 못했어요. 다시 시도해 주세요.'));
      await unmount(tester);
      LocalOwnerChange.afterCheckpoint = null;

      await tester.runAsync(() async {
        await expectLater(
          LocalDbService.dbOwner(),
          throwsA(isA<OwnerChangeRejected>()),
        );
      });
      expect(await local.currentKakaoId(), _a);

      var officialLogins = 0;
      SetupScreen.standaloneLoginOverride = (username, _) async {
        officialLogins++;
        expect(username, _official);
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(
          AppPrefsKeys.officialSessionEpoch,
          'new-fixture-epoch',
        );
        await const FlutterSecureStorage().write(
          key: StandaloneAuthService.sessionStorageKey,
          value: const OfficialSession(
            token: 'fixture-token',
            username: _official,
            epoch: 'new-fixture-epoch',
            cookies: {'JSESSIONID': 'fixture-value'},
          ).encode(),
        );
      };
      addTearDown(() => SetupScreen.standaloneLoginOverride = null);
      await tester.pumpWidget(
        MaterialApp(
          home: SetupScreen(
            initialMode: AppMode.standalone,
            accountRecovery: true,
            localOwnerIdentity: local,
          ),
        ),
      );
      await _until(
        tester,
        find.text('연결 계정 변경이 중단됐어요. 신고와 메모는 이 휴대폰에 남아 있어요.'),
      );
      await tester.enterText(
        find.widgetWithText(TextField, '아이디'),
        'another-fixture',
      );
      await tester.enterText(
        find.widgetWithText(TextField, '비밀번호'),
        'fixture-password',
      );
      await _tap(tester, find.widgetWithText(FilledButton, '로그인'));
      await _until(tester, find.text('이 휴대폰 자료에 쓰던 안전신문고 아이디로 로그인해 주세요.'));
      expect(officialLogins, 0);

      backend.memberId = int.parse(_a);
      await tester.enterText(find.widgetWithText(TextField, '아이디'), _official);
      await _tap(tester, find.widgetWithText(FilledButton, '로그인'));
      await _tap(tester, find.text('카카오계정 직접 입력'));
      await _tap(tester, find.text('이 계정 연결하기'));
      await _until(
        tester,
        find.text('변경할 때 확인한 카카오 계정과 달라요. 이 휴대폰에 연결된 카카오 계정으로 다시 로그인해 주세요.'),
      );
      expect(officialLogins, 1);
      expect(await local.currentKakaoId(), _a);
      expect(
        await tester.runAsync(LocalOwnerChange.interruptedChange),
        isNotNull,
      );

      backend.memberId = int.parse(_b);
      await _tap(tester, find.byKey(const Key('resumeInterruptedOwnerChange')));
      await _tap(tester, find.text('카카오계정 직접 입력'));
      await _tap(tester, find.text('이 계정 연결하기'));
      final elapsed = Stopwatch()..start();
      while (find
              .byKey(const Key('resumeInterruptedOwnerChange'))
              .evaluate()
              .isNotEmpty &&
          elapsed.elapsed < const Duration(seconds: 10)) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 40));
      }
      expect(
        find.byKey(const Key('resumeInterruptedOwnerChange')),
        findsNothing,
      );
      expect(officialLogins, 1);
      expect(await tester.runAsync(LocalDbService.dbOwner), _b);
      expect(await local.currentKakaoId(), _b);
      expect(server.count('/consent'), 0);
      expect(server.count('/connections'), 0);
      await unmount(tester);
    },
  );

  testWidgets(
    '429 with Retry-After bars a second binding request on the same screen',
    (tester) async {
      server.onBindingCheck = (_) => http.Response(
        '{"error":{"code":"rate_limited"}}',
        429,
        headers: {'Retry-After': '30'},
      );
      await begin(tester);
      await _until(tester, find.text('계정을 여러 번 확인했어요. 잠시 뒤 다시 확인해 주세요.'));
      await _tap(tester, find.byKey(const Key('sharingSetupLogin')));
      expect(server.count('/binding-check'), 1);
      expect(server.count('/policy'), 0);
      expect(server.count('/connections'), 0);
      await unmount(tester);
    },
  );

  testWidgets('binding conflict hides a v1 nickname after fallback', (tester) async {
    await seedLegacyUnsharedOwnerChange(store);
    final protocols = <int>[];
    server.onBindingCheck = (request) {
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      final protocol = body['protocol'] as int;
      protocols.add(protocol);
      if (protocol == 2) return _json(_unsupportedProtocol, 400);
      return _json({
        'protocol': 1,
        'state': 'other',
        'binding_revision': _revision,
        'hint': {'nickname_masked': '하**', 'email_masked': 'm**@***'},
      });
    };
    await begin(tester);
    await _until(tester, find.text('연결한 계정으로 로그인'));
    expect(find.text('이메일 m**@***'), findsOneWidget);
    expect(find.textContaining('닉네임'), findsNothing);
    expect(find.textContaining('하**'), findsNothing);
    expect(protocols, [2, 1]);
    await unmount(tester);
  });

  test(
    'binding check falls back to every response in the pinned v1 fixture',
    () async {
      final bytes = await File(
        'test/fixtures/community-account/binding-check-v1.json',
      ).readAsBytes();
      expect(
        sha256.convert(bytes).toString(),
        '3d1726c25ee35a49fefde3bd0c5ba31a49b674fa09e2608fe93eade5ae941da4',
      );
      final fixture = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
      final requests = fixture['requests'] as Map<String, dynamic>;
      final responses = fixture['responses'] as Map<String, dynamic>;
      const states = {
        'mine': CommunityBindingState.mine,
        'unbound': CommunityBindingState.unbound,
        'other': CommunityBindingState.other,
        'other_nickname_only': CommunityBindingState.other,
        'other_email_only': CommunityBindingState.other,
        'other_no_hint': CommunityBindingState.other,
        'account_bound_elsewhere': CommunityBindingState.accountBoundElsewhere,
        'confirmed': CommunityBindingState.confirmed,
        'wrong_account': CommunityBindingState.wrongAccount,
        'binding_changed': CommunityBindingState.bindingChanged,
      };
      expect(responses.keys, unorderedEquals(states.keys));
      for (final entry in responses.entries) {
        final state = states[entry.key]!;
        final rechecking = switch (state) {
          CommunityBindingState.confirmed ||
          CommunityBindingState.wrongAccount ||
          CommunityBindingState.bindingChanged => true,
          _ => false,
        };
        final requestBody = requests[rechecking ? 'recheck' : 'initial'] as Map;
        final body = entry.value as Map<String, Object?>;
        final protocols = <int>[];
        server.onBindingCheck = (request) {
          expect(request.method, 'POST');
          expect(request.url.path, endsWith('/${fixture['action']}'));
          expect(request.headers['authorization'], 'Bearer fixture-token');
          final sent = jsonDecode(request.body) as Map<String, dynamic>;
          final protocol = sent['protocol'] as int;
          protocols.add(protocol);
          expect(sent, {...requestBody, 'protocol': protocol});
          if (protocol == 2) return _json(_unsupportedProtocol, 400);
          return _json(body);
        };
        final response = await server.accountClient().bindingCheck(
          accessToken: 'fixture-token',
          datasetKey: requestBody['dataset_key'] as String,
          expectedBindingRevision:
              requestBody['expected_binding_revision'] as String?,
        );
        expect(response.state, state, reason: entry.key);
        expect(protocols, [2, 1], reason: entry.key);
        expect(response.raw, body, reason: entry.key);
        final hint = body['hint'] as Map?;
        expect(
          response.maskedNickname,
          hint?['nickname_masked'],
          reason: entry.key,
        );
        expect(response.maskedEmail, hint?['email_masked'], reason: entry.key);
      }

      final errors = fixture['errors'] as Map<String, dynamic>;
      for (final entry in errors.entries) {
        final envelope = entry.value as Map<String, dynamic>;
        final body = envelope['body'] as Map<String, dynamic>;
        final error = body['error'] as Map<String, dynamic>;
        final status = envelope['status'] as int;
        server.onBindingCheck = (_) => http.Response.bytes(
          utf8.encode(jsonEncode(body)),
          status,
          headers: (envelope['headers'] as Map).cast<String, String>(),
        );
        await expectLater(
          server.accountClient().bindingCheck(
            accessToken: 'fixture-token',
            datasetKey: (requests['initial'] as Map)['dataset_key'] as String,
          ),
          throwsA(
            isA<CommunityAccountError>()
                .having((e) => e.httpStatus, 'status', status)
                .having((e) => e.code, 'code', error['code'])
                .having((e) => e.transient, 'retryable', error['retryable'])
                .having(
                  (e) => e.retryAfterSeconds,
                  'wait',
                  error['retryAfterSeconds'],
                ),
          ),
          reason: entry.key,
        );
      }
    },
  );

  test(
    'binding check rejects 404 and invalid masks and respects a dated Retry-After',
    () async {
      Future<CommunityBindingCheck> read() =>
          server.accountClient().bindingCheck(
            accessToken: 'fixture-token',
            datasetKey: datasetKeyForOfficialId(_official),
          );

      server.onBindingCheck = (_) =>
          http.Response('{"protocol":2,"state":"unbound"}', 404);
      await expectLater(
        read(),
        throwsA(
          isA<CommunityAccountError>().having(
            (e) => e.httpStatus,
            'status',
            404,
          ),
        ),
      );

      server.onBindingCheck = (_) => _json({
        'protocol': 2,
        'state': 'other',
        'binding_revision': _revision,
        'hint': {'email_masked': 'full@example.test'},
      });
      await expectLater(
        read(),
        throwsA(
          isA<CommunityAccountError>().having(
            (e) => e.code,
            'code',
            'binding_check_invalid',
          ),
        ),
      );

      server.onBindingCheck = (_) => http.Response(
        '{"error":{"code":"rate_limited","retryAfterSeconds":2}}',
        429,
        headers: {
          'Retry-After': HttpDate.format(
            DateTime.now().add(const Duration(minutes: 2)),
          ),
        },
      );
      await expectLater(
        read(),
        throwsA(
          isA<CommunityAccountError>().having(
            (e) => e.retryAfterSeconds,
            'wait',
            greaterThan(60),
          ),
        ),
      );
    },
  );

  test('binding check rejects extra v2 keys and unsafe masks', () async {
    const valid = {
      'protocol': 2,
      'state': 'other',
      'binding_revision': _revision,
      'hint': {'email_masked': 'abc***@e***.test'},
    };
    final invalid = [
      {...valid, 'protocol': 1},
      {...valid, 'protocol': 2.0},
      {...valid, 'extra': true},
      {...valid, 'hint': {}},
      {...valid, 'hint': {'nickname_masked': '하**'}},
      {
        ...valid,
        'hint': {'email_masked': null, 'nickname_masked': null},
      },
      {
        ...valid,
        'hint': {'email_masked': null, 'extra': true},
      },
      for (final email in [
        42,
        'm**@***',
        'abcd***@e***.test',
        'abc***@example.test',
        'abc***@e***.-test',
        'abc***@e***.test-',
        'abc***@e***.test\n',
        'abc***@e***.te\u0000st',
        'abc***@e***.te\u202est',
        'a b***@e***.test',
      ])
        {...valid, 'hint': {'email_masked': email}},
    ];
    for (final response in invalid) {
      final before = server.count('/binding-check');
      server.onBindingCheck = (_) => _json(response);
      await expectLater(
        server.accountClient().bindingCheck(
          accessToken: 'fixture-token',
          datasetKey: datasetKeyForOfficialId(_official),
        ),
        throwsA(
          isA<CommunityAccountError>().having(
            (e) => e.code,
            'code',
            'binding_check_invalid',
          ),
        ),
        reason: jsonEncode(response),
      );
      expect(server.count('/binding-check'), before + 1);
    }
  });

  test('binding check fallback rejects a v2 hint in a v1 success', () async {
    server.onBindingCheck = (request) {
      final body = jsonDecode(request.body) as Map;
      if (body['protocol'] == 2) return _json(_unsupportedProtocol, 400);
      return _json({
        'protocol': 1,
        'state': 'other',
        'binding_revision': _revision,
        'hint': {'nickname_masked': null, 'email_masked': 'abc***@e***.test'},
      });
    };
    await expectLater(
      server.accountClient().bindingCheck(
        accessToken: 'fixture-token',
        datasetKey: datasetKeyForOfficialId(_official),
      ),
      throwsA(
        isA<CommunityAccountError>().having(
          (e) => e.code,
          'code',
          'binding_check_invalid',
        ),
      ),
    );
    expect(server.count('/binding-check'), 2);
  });

  test('binding check only falls back on HTTP 400 unsupported_protocol', () async {
    Future<CommunityBindingCheck> read() => server.accountClient().bindingCheck(
      accessToken: 'fixture-token',
      datasetKey: datasetKeyForOfficialId(_official),
    );
    final protocols = <int>[];
    for (final (status, code) in [
      (400, 'invalid_request'),
      (401, 'auth_required'),
      (403, 'kakao_required'),
      (429, 'rate_limited'),
      (500, 'server_error'),
      (429, 'unsupported_protocol'),
      (null, 'offline'),
    ]) {
      protocols.clear();
      server.onBindingCheck = (request) {
        protocols.add((jsonDecode(request.body) as Map)['protocol'] as int);
        if (status == null) throw http.ClientException('fixture offline');
        return _json({'error': {'code': code}}, status);
      };
      await expectLater(
        read(),
        throwsA(
          isA<CommunityAccountError>()
              .having((e) => e.code, 'code', code)
              .having((e) => e.httpStatus, 'status', status),
        ),
      );
      expect(protocols, [2], reason: '$status $code');
    }

    protocols.clear();
    server.onBindingCheck = (request) {
      protocols.add((jsonDecode(request.body) as Map)['protocol'] as int);
      return _json(_unsupportedProtocol, 400);
    };
    await expectLater(
      read(),
      throwsA(
        isA<CommunityAccountError>().having(
          (e) => e.code,
          'code',
          'unsupported_protocol',
        ),
      ),
    );
    expect(protocols, [2, 1]);
  });
}
