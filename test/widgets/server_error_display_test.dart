import 'package:shared_preferences/shared_preferences.dart';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/upload_pause.dart';
import 'package:safetyreport/community/update_requirement.dart';
import 'package:safetyreport/screens/community_onboarding_screen.dart';
import 'package:safetyreport/screens/update_required_screen.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/community_server_link_service.dart';
import 'package:safetyreport/services/maintenance_service.dart';
import 'package:safetyreport/services/server_error_message.dart';
import 'package:safetyreport/widgets/upload_pause_banner.dart';

import '../community/fake_account.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    setUpSecureStorage();
  });
  for (final code in [
    'busy',
    'rate_limited',
    'consent_revoked',
    'consent_outdated',
    'writer_superseded',
    'schema_invalid',
    'payload_hash_mismatch',
  ]) {
    testWidgets(
      'onboarding shows app Korean for $code, never the server text',
      (tester) async {
        final auth = StubAuthService()
          ..setPhase(CommunityAccountPhase.connected);
        final client = MockClient(
          (_) async => http.Response(
            jsonEncode({
              'error': {
                'code': code,
                'message': 'Service is busy, retry shortly.',
              },
            }),
            503,
          ),
        );
        addTearDown(client.close);
        final api = CommunityAccountClient(
          supabaseUrl: 'https://fixture.test',
          publishableKey: 'fixture',
          client: client,
        );
        final gate = CommunityGate(
          config: testAuthConfig(),
          auth: auth,
          accountClient: api,
          configStatus: () => 'ok',
          appMode: () => 'standalone',
          officialAccountId: () async => null,
          checkDataOwner: ownerOk,
        );
        addTearDown(gate.dispose);
        await tester.pumpWidget(
          MaterialApp(
            home: CommunityOnboardingScreen(
              gate: gate,
              auth: auth,
              accountClient: api,
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text(serverErrorMessage(code)), findsOneWidget);
        expect(find.textContaining('Service is busy'), findsNothing);
      },
    );
  }

  testWidgets(
    'operator notices remain unchanged, including abbreviations and stored verdicts',
    (tester) async {
      const requirement = UpdateRequirement(
        locked: true,
        message: 'CSV 파일 안내를 확인해 주세요.',
      );
      final auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
      await tester.pumpWidget(
        MaterialApp(
          home: UpdateRequiredScreen(requirement: requirement, auth: auth),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('CSV 파일 안내를 확인해 주세요.'), findsOneWidget);
      expect(
        find.text(serverErrorMessage('client_upgrade_required')),
        findsNothing,
      );
      expect(requirement.message, 'CSV 파일 안내를 확인해 주세요.');
      expect(requirement.locked, isTrue);

      final pause = UploadPause(
        paused: true,
        source: '503',
        savedAt: 123,
        resumeAt: 456,
        message: 'Wi-Fi 점검 안내',
      );
      UploadPause.current.value = pause;
      addTearDown(() => UploadPause.current.value = null);
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: UploadPauseBanner())),
      );
      expect(
        find.text('Wi-Fi 점검 안내'),
        findsOneWidget,
      );
      expect(find.text(serverErrorMessage('maintenance')), findsNothing);
      expect(UploadPause.current.value, same(pause));
      expect(UploadPause.current.value!.resumeAt, 456);
    },
  );

  test(
    'external account errors use Korean; app job fields and log codes stay intact',
    () {
      final status = CommunityServerStatus.tryParse({
        'state': 'reauth_required',
        'last_error': {
          'code': 'busy',
          'message': 'Service is busy, retry shortly.',
        },
      });
      expect(status!.lastErrorMessage, serverErrorMessage('busy'));
      expect(status.lastErrorCode, 'busy');
      final link = CommunityGateLinkResult.parse(
        401,
        '{"code":"client_upgrade_required","message":"Please upgrade"}',
      );
      expect(link.message, serverErrorMessage('client_upgrade_required'));
      expect(link.code, 'client_upgrade_required');
      expect(link.httpStatus, 401);
      final job = MaintenanceJob.fromJson({
        'key': 'job',
        'label': 'CSV 자료 정리',
        'state': 'error',
        'done': 3,
        'total': 10,
        'message': 'EXIF 확인 중',
        'log': ['SPP-2610-1234567 건너뜀(parse_failed: FormatException)'],
      });
      expect(job.message, 'EXIF 확인 중');
      expect(job.log.single, 'SPP-2610-1234567 건너뜀(parse_failed: FormatException)');
      expect(job.done, 3);
      expect(job.total, 10);
      expect(job.state, 'error');
    },
  );
}
