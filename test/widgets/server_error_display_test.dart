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
    'update and pause surfaces hide English without changing stored verdicts',
    (tester) async {
      const requirement = UpdateRequirement(
        locked: true,
        message: 'Please upgrade your client.',
      );
      final auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
      await tester.pumpWidget(
        MaterialApp(
          home: UpdateRequiredScreen(requirement: requirement, auth: auth),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Please upgrade your client.'), findsNothing);
      expect(
        find.text(serverErrorMessage('client_upgrade_required')),
        findsOneWidget,
      );
      expect(requirement.message, 'Please upgrade your client.');
      expect(requirement.locked, isTrue);

      final pause = UploadPause(
        paused: true,
        source: '503',
        savedAt: 123,
        resumeAt: 456,
        message: 'Uploads are paused for server maintenance.',
      );
      UploadPause.current.value = pause;
      addTearDown(() => UploadPause.current.value = null);
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: UploadPauseBanner())),
      );
      expect(
        find.text('Uploads are paused for server maintenance.'),
        findsNothing,
      );
      expect(find.text(serverErrorMessage('maintenance')), findsOneWidget);
      expect(UploadPause.current.value, same(pause));
      expect(UploadPause.current.value!.resumeAt, 456);
    },
  );

  test(
    'legacy account and maintenance errors use Korean; status/code/progress stay intact',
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
        'label': 'Cleanup',
        'state': 'error',
        'done': 3,
        'total': 10,
        'message': 'Internal server error',
        'log': ['Error: Internal failure'],
      });
      expect(job.message, '작업을 마치지 못했어요. 잠시 뒤 다시 시도해 주세요.');
      expect(job.log.single, '작업 상태를 확인하고 있어요.');
      expect(job.done, 3);
      expect(job.total, 10);
      expect(job.state, 'error');
    },
  );
}
