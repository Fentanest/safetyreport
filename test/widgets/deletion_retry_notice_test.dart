// D309: 삭제 대기 안내와 "삭제 요청 다시 보내기" 화면. 승인 문구를 글자 그대로 단언한다.
// 표시는 메모리 가짜 hook(같은 requestDeletion 순서)으로 둔다 — 실제 표시·순서는
// test/community/deletion_retry_test.dart 가 실제 community.db 로 본다.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/community/deletion_retry.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/upload/community_uploader.dart'
    show UploadRunResult;
import 'package:safetyreport/community/upload_hooks.dart';
import 'package:safetyreport/widgets/community_upload_panel.dart';
import 'package:safetyreport/widgets/deletion_retry_notice.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../community/fake_account.dart';

const _notice =
    "공유한 자료 삭제 요청의 결과를 확인하지 못해 공유를 멈췄어요. 아래 '삭제 요청 다시 보내기'를 눌러 주세요.";
const _button = '삭제 요청 다시 보내기';
const _done = '공유한 자료 삭제를 요청했어요. 다음에 연결을 확인할 때 새 연결을 등록해요.';
const _unconfirmed =
    '삭제 요청 결과를 확인하지 못했어요. 확인될 때까지 공유를 멈췄어요. 네트워크를 확인한 뒤 다시 요청해 주세요.';

class _Gate extends CommunityGate {
  _Gate() : super(config: testAuthConfig(), configStatus: () => 'ok');
  int handled = 0;
  @override
  Future<bool> handleContributionsDeleted() async {
    handled++;
    return CommunityUploadHooks.contributionsDeletedNow();
  }

  @override
  void startPolling() {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // 메모리 표시: id → state.
  late Map<String, String> marks;
  late int central;
  late http.Response Function() reply;
  Completer<void>? hold;
  late _Gate gate;
  late StubAuthService auth;

  CommunityAccountClient client() => CommunityAccountClient(
    supabaseUrl: 'https://proj.supabase.test',
    publishableKey: 'sb_publishable_test',
    client: MockClient((req) async {
      central++;
      if (hold != null) await hold!.future;
      return reply();
    }),
  );

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    marks = {'old': 'prepared'};
    central = 0;
    hold = null;
    reply = () => http.Response(jsonEncode({'deletion_id': 'd-1'}), 200);
    DeletionRetry.resetForTest();
    var n = 0;
    CommunityUploadHooks.beginDeletion = () async {
      final id = 'new-${n++}';
      marks[id] = 'prepared';
      return id;
    };
    CommunityUploadHooks.cancelDeletion = (id) async {
      if (marks[id] == 'prepared') marks.remove(id);
    };
    CommunityUploadHooks.confirmDeletion = () async {
      marks.updateAll((_, _) => 'confirmed');
      marks.removeWhere((_, s) => s == 'confirmed');
    };
    CommunityUploadHooks.onContributionsDeleted = () async => marks.isEmpty;
    gate = _Gate();
    auth = StubAuthService();
  });

  tearDown(() {
    CommunityUploadHooks.beginDeletion = null;
    CommunityUploadHooks.cancelDeletion = null;
    CommunityUploadHooks.confirmDeletion = null;
    CommunityUploadHooks.onContributionsDeleted = null;
    DeletionRetry.resetForTest();
    gate.dispose();
  });

  Future<void> pumpHost(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: DeletionRetryNoticeHost(
            gate: gate,
            auth: auth,
            accountClient: client(),
            markState: () async => marks.isEmpty
                ? DeletionMarkState.none
                : marks.values.every((v) => v == 'confirmed')
                ? DeletionMarkState.cleanupPending
                : DeletionMarkState.unconfirmed,
          ),
        ),
      ),
    );
    await settle(tester);
  }

  testWidgets(
    'with a deletion mark: the approved notice and button, word for word',
    (tester) async {
      await pumpHost(tester);
      expect(find.text(_notice), findsOneWidget);
      expect(find.widgetWithText(FilledButton, _button), findsOneWidget);
    },
  );

  testWidgets(
    'server deleted, phone cleanup left: the restored notice with the same button',
    (tester) async {
      marks = {'old': 'confirmed'};
      await pumpHost(tester);
      expect(
        find.text(
          "서버에서는 삭제했지만 이 휴대폰에 남은 공유 대기 자료를 정리하지 못했어요. 정리될 때까지 공유하지 않아요. 아래 '삭제 요청 다시 보내기'를 눌러 주세요.",
        ),
        findsOneWidget,
      );
      expect(find.text(_notice), findsNothing);
      expect(find.widgetWithText(FilledButton, _button), findsOneWidget);
    },
  );

  test(
    '"지금 공유" blocked by a deletion mark says so; other blocks keep their text',
    () {
      expect(
        uploadRunMessage(
          const UploadRunResult(
            runId: 'r',
            result: 'blocked_gate',
            errorCode: 'deletion_cleanup_pending',
          ),
        ),
        '공유한 자료 삭제 요청의 결과를 확인하지 못해 공유를 멈췄어요.',
      );
      expect(
        uploadRunMessage(
          const UploadRunResult(
            runId: 'r',
            result: 'blocked_gate',
            errorCode: 'update_required',
          ),
        ),
        startsWith('커뮤니티 연결을 확인한 뒤 보내요'),
        reason: 'only the deletion block changes',
      );
    },
  );

  testWidgets(
    'without a mark: nothing is shown (no general "delete my data" entry)',
    (tester) async {
      marks.clear();
      await pumpHost(tester);
      expect(find.text(_notice), findsNothing);
      expect(find.text(_button), findsNothing);
      expect(find.byKey(const Key('deletionRetryNotice')), findsNothing);
    },
  );

  testWidgets(
    'press: one request, success clears the mark and the button goes away',
    (tester) async {
      await pumpHost(tester);
      await tester.tap(find.widgetWithText(FilledButton, _button));
      await settle(tester);
      expect(central, 1);
      expect(gate.handled, 1);
      expect(marks, isEmpty);
      expect(find.text(_button), findsNothing);
      expect(find.text(_notice), findsNothing);
      expect(
        find.text(_done),
        findsOneWidget,
        reason: 'the result stays readable',
      );
    },
  );

  testWidgets(
    'unknown answer: the mark stays and the button can be pressed again',
    (tester) async {
      reply = () => http.Response(
        jsonEncode({
          'error': {'code': 'busy', 'retryable': true},
        }),
        503,
      );
      await pumpHost(tester);
      await tester.tap(find.widgetWithText(FilledButton, _button));
      await settle(tester);
      expect(central, 1);
      expect(gate.handled, 0);
      expect(marks.values, everyElement('prepared'));
      expect(find.text(_unconfirmed), findsOneWidget);
      final button = find.widgetWithText(FilledButton, _button);
      expect(tester.widget<FilledButton>(button).onPressed, isNotNull);
      reply = () => http.Response(jsonEncode({'deletion_id': 'd-2'}), 200);
      await tester.tap(button);
      await settle(tester);
      expect(central, 2);
      expect(marks, isEmpty);
      expect(find.text(_done), findsOneWidget);
    },
  );

  testWidgets('rapid double tap sends one request', (tester) async {
    hold = Completer<void>();
    await pumpHost(tester);
    final button = find.widgetWithText(FilledButton, _button);
    await tester.tap(button);
    await tester.pump();
    expect(
      tester.widget<FilledButton>(button).onPressed,
      isNull,
      reason: 'disabled while the request runs',
    );
    await tester.tap(button, warnIfMissed: false);
    await tester.pump();
    hold!.complete();
    await settle(tester);
    expect(central, 1);
    expect(marks, isEmpty);
  });

  testWidgets('no login: nothing is sent, the Kakao login message is shown', (
    tester,
  ) async {
    auth.tokenResult = null;
    await pumpHost(tester);
    await tester.tap(find.widgetWithText(FilledButton, _button));
    await settle(tester);
    expect(central, 0);
    expect(marks, {'old': 'prepared'});
    expect(find.text('카카오 로그인이 필요해요. 다시 로그인해 주세요.'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, _button), findsOneWidget);
  });

  testWidgets('map tab sharing panel hosts the notice (phone mode only)', (
    tester,
  ) async {
    for (final clientMode in [false, true]) {
      await tester.pumpWidget(
        ChangeNotifierProvider<CommunityGate>.value(
          value: gate,
          child: MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: CommunityUploadPanelHost(
                  sharing: const UploadPanelSharingUnavailable(),
                  loader: ({serverClient}) async =>
                      CommunityPanelData(clientMode: clientMode),
                ),
              ),
            ),
          ),
        ),
      );
      await settle(tester);
      expect(
        find.byType(DeletionRetryNoticeHost),
        clientMode ? findsNothing : findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });
}

Future<void> settle(WidgetTester tester) async {
  for (var i = 0; i < 20; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
    await tester.pump();
  }
}
