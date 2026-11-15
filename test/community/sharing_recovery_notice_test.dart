// 막혔던 사용자의 안내 1회 카드: 과거 동의가 있으면 보인다. 확인하면 영속 의도를
// 남기고 공유 시작을 호출한다. 206·카카오 SDK 없이 가짜로 돈다.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/consent_history.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/widgets/sharing_recovery_notice.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'fake_account.dart';

class _FakeGate extends CommunityGate {
  _FakeGate()
    : super(config: testAuthConfig(), configStatus: () => 'ok');

  bool enter = false;
  bool personal = true;

  @override
  bool get canEnter => enter;

  @override
  bool get personalAllowed => personal;

  CommunityAccountStatus? canned;

  @override
  CommunityAccountStatus? get lastStatus => canned;

  @override
  Future<bool> refreshAfterChange() async {
    canned ??= CommunityAccountStatus.parse(statusJson());
    return true;
  }

  @override
  void startPolling() {}
}

class _FakeProvider extends ReportProvider {
  @override
  String get standaloneUsername => 'user1';
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 20; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory dir;
  late CommunityStore store;
  late _FakeGate gate;
  late _FakeProvider provider;
  late List<ShareUploadStartReason> reasons;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    SharingScope.resetForTest();
    SharingStarter.resetForTest();
    SharingScope.install(SharingStatusService());
    dir = await Directory.systemTemp.createTemp('recovery-card-');
    store = await CommunityStore.open(
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    // setUp에서 미리 심는다(위젯 본문의 실제 I/O는 멈출 수 있다).
    await ConsentHistory(store).event(
      'fp',
      'ok',
      'server-status',
      status: {
        'consent': {'state': 'active'},
      },
      grant: 'grant-1',
    );
    gate = _FakeGate();
    addTearDown(gate.dispose);
    provider = _FakeProvider();
    addTearDown(provider.dispose);
    reasons = [];
    ShareUploadProgress progressFor(ShareUploadScope scope) =>
        ShareUploadProgress(
          scope: scope,
          phase: ShareUploadPhase.collecting,
          checkedReports: 10,
          completedReports: 4,
          pendingReports: 6,
          collectionComplete: false,
          updatedAt: DateTime.utc(2026, 11, 14),
        );
    SharingStarter.install(
      starter: (scope, {required reason}) async {
        reasons.add(reason);
        return progressFor(scope);
      },
    );
  });

  tearDown(() async {
    try {
      await CommunityStore.closeForTest('${dir.path}/community.db');
    } catch (_) {}
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  Widget cardWithEvidence({bool complete = false}) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider<ReportProvider>.value(value: provider),
        ChangeNotifierProvider<CommunityGate>.value(value: gate),
      ],
      child: MaterialApp(
        home: Scaffold(
          body: SharingRecoveryNotice(
            store: store,
            sessionFingerprint: () async => 'fp',
            sessionOwnerId: () async => 'user-uuid-1',
            dbOwner: () async => '12345',
            localDatasetId: 'local-test',
            recordConsent: (_) async {},
            progressReader: (scope) async => ShareUploadProgress(
              scope: scope,
              phase: complete
                  ? ShareUploadPhase.complete
                  : ShareUploadPhase.collecting,
              checkedReports: 10,
              completedReports: complete ? 10 : 4,
              pendingReports: complete ? 0 : 6,
              collectionComplete: complete,
              updatedAt: DateTime.utc(2026, 11, 14),
            ),
          ),
        ),
      ),
    );
  }

  testWidgets('shows the notice with past consent', (tester) async {
    await tester.pumpWidget(cardWithEvidence());
    await _settle(tester);
    expect(find.textContaining('이제 앱을 계속 사용할 수 있어요'), findsOneWidget);
    expect(find.byKey(const Key('sharingRecoveryConfirm')), findsOneWidget);
  });

  testWidgets('confirm without sharing asks to open setup', (tester) async {
    await tester.pumpWidget(cardWithEvidence());
    await _settle(tester);
    await tester.tap(find.byKey(const Key('sharingRecoveryConfirm')));
    await _settle(tester);
    expect(reasons, isEmpty);
    expect(find.byKey(const Key('sharingRecoveryOpenSetup')), findsOneWidget);
  });

  testWidgets('confirm records intent and starts recovery', (tester) async {
    gate.enter = true;
    gate.canned = CommunityAccountStatus.parse(statusJson());
    await tester.pumpWidget(cardWithEvidence());
    await _settle(tester);
    await tester.tap(find.byKey(const Key('sharingRecoveryConfirm')));
    await _settle(tester);
    expect(reasons, [ShareUploadStartReason.existingConsentRecoveryConfirmed]);
    // 확인 뒤에는 안내가 사라진다.
    expect(find.byKey(const Key('sharingRecoveryConfirm')), findsNothing);    await tester.pumpWidget(Container());
  });
}
