import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/ownership/admission.dart'
    show ownershipUploadKey;
import 'package:safetyreport/community/update_requirement.dart';
import 'package:safetyreport/services/app_version.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/widgets/ownership_upload_card.dart';
import 'package:safetyreport/community/ownership/support_summary.dart';
import 'package:safetyreport/community/ownership/upload_gate.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import '../community/ownership/support_summary_test.dart'
    show blocked, summary, inquiry;

void main() {
  testWidgets(
    'required copy, buttons, no pause override or other-owner identifiers',
    (tester) async {
      var queries = 0, inquiries = 0, exports = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: OwnershipUploadCard(
              control: AccountUploadControl.parse(blocked()),
              onInquiry: () => inquiries++,
              onSummary: () => exports++,
              onRefresh: () => queries++,
            ),
          ),
        ),
      );
      expect(find.text('공유가 보류됐어요'), findsOneWidget);
      expect(find.textContaining('휴대폰에 저장된 신고는 지워지지 않아요.'), findsOneWidget);
      expect(find.text('문의 ID: $inquiry'), findsOneWidget);
      expect(find.text(ownershipPublicAttachmentGuide), findsOneWidget);
      expect(ownershipPublicAttachmentGuide, contains('스크린샷'));
      expect(ownershipPublicAttachmentGuide, contains('저장소 관리자'));
      expect(ownershipPublicAttachmentGuide, isNot(contains('누구나 삭제')));
      expect(find.text('차단 해제'), findsNothing);
      await tester.tap(find.text('문의하기'));
      await tester.tap(find.text('마스킹 요약 저장·공유'));
      await tester.tap(find.text('상태 다시 확인'));
      expect([inquiries, exports, queries], [1, 1, 1]);
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'preview optional field removal, all evidence removal, cancellation',
    (tester) async {
      OwnershipSupportSummary? result;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                result = await previewOwnershipSummary(
                  context,
                  OwnershipSupportSummary.parse(summary()),
                );
              },
              child: const Text('preview'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('preview'));
      await tester.pumpAndSettle();
      expect(find.text(ownershipPublicAttachmentGuide), findsOneWidget);
      await tester.tap(find.text('신고 날짜'));
      await tester.pumpAndSettle();
      final text = tester
          .widgetList<SelectableText>(find.byType(SelectableText))
          .map((w) => w.data ?? '')
          .join();
      expect(text, isNot(contains('report_day')));
      expect(text, contains('content_fingerprint'));
      await tester.tap(find.text('마스킹 근거 1'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('이 요약 사용'));
      await tester.pumpAndSettle();
      expect(result!.evidence, isEmpty);
      result = null;
      await tester.tap(find.text('preview'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('취소'));
      await tester.pumpAndSettle();
      expect(result, isNull);
    },
  );

  // Issue #171 remainder: both interactive /status 200 paths in
  // OwnershipUploadCardHost (_refresh and _summary fallback) apply
  // UpdateRequirement.applyStatus.
  for (final triggerButton in ['상태 다시 확인', '문의하기']) {
    testWidgets(
      'Issue 171: OwnershipUploadCardHost ($triggerButton) applies UpdateRequirement lock on status 200',
      (tester) async {
        sqfliteFfiInit();
        databaseFactory = databaseFactoryFfiNoIsolate;
        SharedPreferences.setMockInitialValues({});
        FlutterSecureStorage.setMockInitialValues({});
        UpdateRequirement.versionForTest = '2.7.20';
        CommunityAccountClient.versionForTest = '2.7.20';
        UpdateRequirement.current.value = UpdateRequirement.unlocked;
        AppVersion.value = '2.7.20';
        final dir = await tester.runAsync(
          () => Directory.systemTemp.createTemp('ownership-update-lock-'),
        );
        late CommunityStore store;
        const owner = '550e8446-9f2c-4c34-a311-9be4b4738222';
        const loginTag = '9d6a5431-1e22-4b78-a111-776655443322';
        await tester.runAsync(() async {
          store = await CommunityStore.open(
            path: '${dir!.path}/community.db',
            scopeRoot: '${dir.path}/scope',
            factory: databaseFactoryFfiNoIsolate,
          );
          final dbInc = (await store.meta('db_incarnation'))!;
          await store.db.execute(AuthCommitFence.schema);
          await store.db.insert('auth_authority', {
            'id': 1,
            'format_version': 1,
            'db_incarnation': dbInc,
            'auth_generation': 1,
            'phase': 'stable',
            'owner_id': owner,
            'login_instance': loginTag,
            'last_completed_op_id': loginTag,
            'last_completed_descriptor': AuthTransitionTarget.login(
              owner,
              loginTag,
            ).descriptor,
            'last_completed_generation': 1,
            'last_completed_phase': 'stable',
          });
          await store.setMeta(
            ownershipUploadKey(dbInc, owner),
            jsonEncode(blocked()),
          );
        });
        addTearDown(() async {
          UpdateRequirement.versionForTest = null;
          CommunityAccountClient.versionForTest = null;
          UpdateRequirement.current.value = UpdateRequirement.unlocked;
          AppVersion.value = null;
          await tester.runAsync(() async {
            await store.db.close();
            await dir!.delete(recursive: true);
          });
        });

        final storage = const FlutterSecureStorage();
        final claims = base64Url
            .encode(utf8.encode(jsonEncode({'sub': owner, 'exp': 4102444800})))
            .replaceAll('=', '');
        await tester.runAsync(
          () => storage.write(
            key: CommunityAuthService.sessionKey,
            value: jsonEncode({
              'v': 1,
              'state': 'active',
              'user_id': owner,
              'kakao_id': '12345',
              'connected_at': '2026-12-01T00:00:00.000Z',
              'login_instance': loginTag,
              'access_token': 'fixture.$claims.sig',
              'refresh_token': 'fixture-refresh',
              'expires_at': 4102444800,
            }),
          ),
        );
        final statusBody = {
          'protocol': 1,
          'gate': {'kakao': true, 'consent': true, 'can_enter': true},
          'account_upload': blocked(),
          'client_requirement': {
            'min_version': {'pc': null, 'mobile': '2.7.24'},
            'url': {'pc': null, 'mobile': playStoreUrl},
            'message': '필수 업데이트가 필요해요.',
            'enforce_from': '2026-12-08T00:00:00.000Z',
          },
        };
        final httpClient = MockClient((request) async {
          if (request.url.path.endsWith('/ownership-support-summary')) {
            // Return an unblocked account_upload with summary: null so _summary
            // takes its /status fallback branch (ownership_upload_card.dart:295).
            return http.Response(
              jsonEncode({
                'protocol': 3,
                'ownership_block_version': 1,
                'account_upload': {
                  'state': 'allowed',
                  'reason': null,
                  'inquiry_id': null,
                  'revision': '1',
                  'blocked_at': null,
                },
                'summary': null,
              }),
              200,
              headers: const {'content-type': 'application/json'},
            );
          }
          if (request.url.path.endsWith('/status')) {
            return http.Response(
              jsonEncode(statusBody),
              200,
              headers: const {'content-type': 'application/json'},
            );
          }
          if (request.url.path.endsWith('/ownership-snapshot')) {
            return http.Response(
              jsonEncode({
                'protocol': 1,
                'account_upload': blocked(),
                'exclusions': [],
                'pending_rereads': [],
              }),
              200,
              headers: const {'content-type': 'application/json'},
            );
          }
          return http.Response('{}', 404);
        });
        final auth = CommunityAuthService(
          config: CommunityAuthConfig.validate(
            url: 'https://fixture.example',
            key: 'fixture',
          ),
          client: httpClient,
          storage: storage,
        );
        final accountClient = CommunityAccountClient(
          supabaseUrl: 'https://fixture.example',
          publishableKey: 'fixture',
          client: httpClient,
        );

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: OwnershipUploadCardHost(
                auth: auth,
                store: store,
                accountClient: accountClient,
              ),
            ),
          ),
        );
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump();
          if (find.text(triggerButton).evaluate().isNotEmpty) break;
        }
        expect(find.text(triggerButton), findsOneWidget);
        expect(UpdateRequirement.isLocked, isFalse);

        await tester.tap(find.text(triggerButton));
        for (var i = 0; i < 60 && !UpdateRequirement.isLocked; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump();
        }
        expect(UpdateRequirement.isLocked, isTrue);
        expect(UpdateRequirement.current.value.minVersion, '2.7.24');
      },
    );
  }
}
