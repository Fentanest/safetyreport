import 'dart:convert';

import 'package:community_attestation/community_attestation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/attestation/attestation_issue.dart';
import 'package:safetyreport/community/attestation/session_contract.dart';
import 'package:safetyreport/community/upload/community_uploader.dart';
import 'package:safetyreport/community/v3/app_runtime.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/wire.dart' show v3Hash;
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/widgets/community_upload_panel.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../community/fake_account.dart';
import '../community/uploader_test.dart' show FakeGate, FakeTokens;
import '../community/v3/normal_source_fixture.dart';

class _Auth extends StubAuthService {
  String owner = NormalSourceFixture.owner;
  String session = 'test-auth-session';

  @override
  Future<String> sessionUserId() async => owner;

  @override
  Future<String> uploadAttestationSessionIdentity() async => session;

  @override
  Future<({String owner, String loginEpoch})> workLogIdentity() async =>
      (owner: owner, loginEpoch: session);
}

const _integrityMessage = '이 휴대폰은 기기 확인(Google Play 확인)을 통과하지 못했어요.';
const _integrityNextStep =
    '이 휴대폰에서는 지도에 신고를 보낼 수 없어요. 휴대폰 소프트웨어를 바꿨다면(루팅 등) 이 확인을 통과하지 못해요. 다른 휴대폰에서 공유해 주세요.';
const _temporaryMessage = '기기 확인을 지금은 할 수 없어요. 나중에 다시 시도해요.';

void main() {
  testWidgets('map shows only the current upload device verification failure', (
    tester,
  ) async {
    const origin = 'https://example.supabase.co';
    const keyId = '33333333-3333-4333-8333-333333333333';
    const challengeId = '22222222-2222-4222-8222-222222222222';
    final jwk = {'kty': 'EC', 'crv': 'P-256', 'x': 'A' * 43, 'y': 'B' * 43};
    final auth = _Auth()..setPhase(CommunityAccountPhase.connected);
    final previousAuth = CommunityAuthService.instance;
    CommunityAuthService.instance = auth;
    final previousLane = CommunityUploader.stagingBranchForTest;
    CommunityUploader.stagingBranchForTest = true;
    final messenger = tester.binding.defaultBinaryMessenger;
    const permissions = MethodChannel(
      'flutter.baseflow.com/permissions/methods',
    );
    messenger.setMockMethodCallHandler(permissions, (call) async {
      expect(call.method, 'checkPermissionStatus');
      return 1;
    });
    messenger.setMockMethodCallHandler(
      AndroidAttestationProvider.channel,
      (call) async => switch (call.method) {
        'key' => {'public_key_jwk': jwk},
        'deviceInfo' => {'model': 'Synthetic'},
        'sign' => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
        'token' => 'synthetic-proof',
        _ => throw StateError('unexpected attestation call'),
      },
    );
    FlutterSecureStorage.setMockInitialValues({});
    final f = NormalSourceFixture();
    await tester.runAsync(() async {
      await f.open();
      await f.store.setMeta('db_incarnation', 'test-db-incarnation');
      await (await SharedPreferences.getInstance()).setString(
        AppPrefsKeys.appMode,
        AppMode.standalone.name,
      );
      await f.seed(1);
      await f.observe(1, 'pending upload');
    });
    addTearDown(() async {
      CommunityAuthService.instance = previousAuth;
      CommunityUploader.stagingBranchForTest = previousLane;
      messenger.setMockMethodCallHandler(permissions, null);
      messenger.setMockMethodCallHandler(
        AndroidAttestationProvider.channel,
        null,
      );
      await f.close();
    });

    final uploader = CommunityUploader(
      appMode: () async => AppMode.standalone,
      supabaseUrl: origin,
      publishableKey: 'test',
      clientVersion: 'test',
      gate: FakeGate(),
      tokens: FakeTokens(),
      sharing: f.sharing,
      openStore: () async => f.store,
    );

    final binding = {
      for (final key in IssuedUploadScope.keys) key: f.context[key],
      'account_id': NormalSourceFixture.owner,
      'consent_epoch': 1,
    };
    Future<void> prove(int status, {String? reason}) async {
      var attempts = 0;
      final client = MockClient((request) async {
        if (request.url.path.endsWith('/attestation/nonce')) {
          return http.Response(
            jsonEncode({
              'protocol': 3,
              'challenge_id': challengeId,
              'key_id': keyId,
              'key_fingerprint': v3Hash(jwk),
              'request_hash': 'A' * 43,
            }),
            200,
          );
        }
        expect(request.url.path, endsWith('/attestation/session'));
        attempts++;
        if (status != 200) {
          return http.Response(
            jsonEncode({
              'error': {
                'code': status == 403
                    ? 'attestation_failed'
                    : 'attestation_unavailable',
                'reason_code': reason,
                'retryable': status == 503,
              },
            }),
            status,
            headers: {'retry-after': '31'},
          );
        }
        final now = DateTime.now().toUtc();
        return http.Response(
          jsonEncode({
            'protocol': 3,
            'purpose': 'upload',
            'account_id': auth.owner,
            'key_id': keyId,
            'session_id': '44444444-4444-4444-8444-444444444444',
            'policy_version': null,
            'upload_scope': binding,
            'issued_at': now
                .subtract(const Duration(seconds: 1))
                .toIso8601String(),
            'renew_after': now
                .add(const Duration(minutes: 10))
                .toIso8601String(),
            'expires_at': now
                .add(const Duration(minutes: 15))
                .toIso8601String(),
          }),
          200,
        );
      });
      try {
        final run = V3AppRuntime.attached(
          auth: auth,
          identity: (await auth.workLogIdentity()),
          client: client,
          api: V3Http(
            origin: origin,
            publicKey: 'test',
            client: client,
            token: ({rejected}) async => 'synthetic-bearer',
            current: () async => true,
          ),
          store: f.store,
        ).prove('upload', context: f.context, sessionBinding: binding);
        if (status == 200) {
          expect((await run)['purpose'], 'upload');
        } else {
          await expectLater(
            run,
            throwsA(
              isA<V3Failure>()
                  .having((error) => error.httpStatus, 'HTTP status', status)
                  .having((error) => error.reason, 'public reason', reason),
            ),
          );
        }
        expect(attempts, 1);
      } finally {
        client.close();
      }
    }

    const permanentReason = 'device_integrity_failed';
    late CommunityPanelData snapshot;
    Future<void> openPanel() async {
      snapshot = (await tester.runAsync(
        () => loadCommunityPanelData(
          sharing: f.sharing,
          uploaderForTest: uploader,
          includeAttestationIssue: true,
        ),
      ))!;
      expect(snapshot.error, isNull);
      expect(snapshot.pending, greaterThan(0));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: CommunityUploadPanelHost(
                key: UniqueKey(),
                sharing: UploadPanelSharingReady(f.sharing),
                showAttestationIssue: true,
                cancellableLoader: ({serverClient, isCancelled}) async =>
                    snapshot,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ExpansionTile, '공유 상태'));
      await tester.pumpAndSettle();
    }

    await tester.runAsync(() => prove(403, reason: permanentReason));
    await openPanel();
    expect(find.text(_integrityMessage), findsOneWidget);
    expect(find.text(_integrityNextStep), findsOneWidget);
    expect(find.textContaining(permanentReason), findsNothing);

    await tester.runAsync(() => prove(503, reason: 'attestation_temporary'));
    await tester.pump();
    expect(find.text(_integrityMessage), findsNothing);
    await openPanel();
    expect(find.text(_temporaryMessage), findsOneWidget);
    expect(find.text(_integrityNextStep), findsNothing);

    await tester.runAsync(() => prove(403, reason: permanentReason));
    await openPanel();
    expect(find.text(_integrityMessage), findsOneWidget);
    await tester.runAsync(() => prove(200));
    await tester.pump();
    expect(find.text(_integrityMessage), findsNothing);
    await openPanel();
    expect(find.text(_integrityMessage), findsNothing);
    expect(find.text(_temporaryMessage), findsNothing);

    // Change the local auth session for the same account to force new proof.
    auth.session = 'second-auth-session';
    await tester.runAsync(() => prove(403, reason: permanentReason));
    await openPanel();
    expect(find.text(_integrityMessage), findsOneWidget);

    await tester.runAsync(
      () => f.store.setContext({
        ...f.context,
        'connection_id': '77777777-7777-4777-8777-777777777777',
      }),
    );
    await openPanel();
    expect(find.text(_integrityMessage), findsNothing);
    await tester.runAsync(() => f.store.setContext(f.context));
    await openPanel();
    expect(find.text(_integrityMessage), findsOneWidget);

    auth.owner = '88888888-8888-4888-8888-888888888888';
    auth.setPhase(CommunityAccountPhase.connected, name: '다른 계정');
    await tester.pump();
    expect(find.text(_integrityMessage), findsNothing);
    await openPanel();
    expect(find.text(_integrityNextStep), findsNothing);

    auth.owner = NormalSourceFixture.owner;
    auth.session = 'third-auth-session';
    await openPanel();
    expect(find.text(_integrityMessage), findsNothing);
    await tester.runAsync(
      () => AttestationIssueStore.save(
        auth.owner,
        const AttestationIssue(
          code: 'attestation_failed',
          reason: permanentReason,
        ),
      ),
    );
    await openPanel();
    expect(find.text(_integrityMessage), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
  });
}
