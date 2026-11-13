import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/widgets/community_account_card.dart';
import 'package:safetyreport/widgets/sr_snack_bar.dart';
import 'package:safetyreport/widgets/sync_exit_guard.dart';

const _exitMessage = '동기화 중에는 앱을 종료할 수 없습니다. 중지 버튼으로 동기화를 멈춰 주세요.';

Future<void> _advance(WidgetTester tester, int seconds) async {
  await tester.pump(Duration(seconds: seconds));
  await tester.pumpAndSettle();
}

Future<
  ({BuildContext context, ValueNotifier<bool> running, VoidCallback leave})
>
_mountSync(WidgetTester tester) async {
  final running = ValueNotifier(true);
  addTearDown(running.dispose);
  late BuildContext context;
  late StateSetter update;
  var visible = true;
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (ctx) {
            context = ctx;
            return StatefulBuilder(
              builder: (_, setState) {
                update = setState;
                return visible
                    ? SyncExitGuard(
                        running: running,
                        child: const Text('sync screen'),
                      )
                    : const Text('another screen');
              },
            );
          },
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return (
    context: context,
    running: running,
    leave: () => update(() => visible = false),
  );
}

Future<
  ({BuildContext context, CommunityAuthService service, VoidCallback leave})
>
_mountAuth(WidgetTester tester) async {
  final service = CommunityAuthService(
    config: CommunityAuthConfig.validate(url: '', key: ''),
  );
  addTearDown(service.state.dispose);
  late BuildContext context;
  late StateSetter update;
  var visible = true;
  await tester.pumpWidget(
    MaterialApp(
      scaffoldMessengerKey: communityAuthMessengerKey,
      home: Scaffold(
        body: Builder(
          builder: (ctx) {
            context = ctx;
            return StatefulBuilder(
              builder: (_, setState) {
                update = setState;
                return visible
                    ? CommunityAuthPrompt(
                        service: service,
                        child: const Text('auth screen'),
                      )
                    : const Text('another screen');
              },
            );
          },
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return (
    context: context,
    service: service,
    leave: () => update(() => visible = false),
  );
}

void _authNotice(CommunityAuthService service, int serial, String text) {
  service.state.value = CommunityAuthState(
    CommunityAccountPhase.connected,
    noticeSerial: serial,
    notice: text,
  );
}

void main() {
  for (final kind in [SrSnackKind.error, SrSnackKind.warning]) {
    testWidgets(
      'back during sync preserves $kind for its duration then shows one notice',
      (tester) async {
        final host = await _mountSync(tester);
        showSrSnack(
          host.context,
          'important',
          kind: kind,
          duration: const Duration(seconds: 3),
        );
        await tester.pumpAndSettle();
        for (var i = 0; i < 3; i++) {
          await tester.binding.handlePopRoute();
          await tester.pump();
        }
        await _advance(tester, 2);
        expect(find.text('important'), findsOneWidget);
        expect(find.text(_exitMessage), findsNothing);
        await _advance(tester, 1);
        expect(find.text(_exitMessage), findsOneWidget);
        await _advance(tester, 4);
        expect(
          find.text(_exitMessage),
          findsNothing,
          reason: 'repeated back presses leave one pending information notice',
        );
      },
    );

    testWidgets(
      'account status information preserves $kind then shows only the latest notice',
      (tester) async {
        final host = await _mountAuth(tester);
        showSrSnack(
          host.context,
          'important',
          kind: kind,
          duration: const Duration(seconds: 3),
        );
        await tester.pumpAndSettle();
        _authNotice(host.service, 1, 'old account notice');
        _authNotice(host.service, 2, 'latest account notice');
        await tester.pump();
        await _advance(tester, 2);
        expect(find.text('important'), findsOneWidget);
        expect(find.text('latest account notice'), findsNothing);
        await _advance(tester, 1);
        expect(find.text('latest account notice'), findsOneWidget);
        expect(find.text('old account notice'), findsNothing);
        await _advance(tester, 4);
        expect(find.text('latest account notice'), findsNothing);
      },
    );
  }

  for (final reason in ['disposed', 'stopped', 'covered']) {
    testWidgets('pending sync notice is omitted when its context is $reason', (
      tester,
    ) async {
      final host = await _mountSync(tester);
      showSrSnack(
        host.context,
        'important',
        kind: SrSnackKind.error,
        duration: const Duration(seconds: 3),
      );
      await tester.pumpAndSettle();
      await tester.binding.handlePopRoute();
      await tester.pump();
      if (reason == 'disposed') host.leave();
      if (reason == 'stopped') host.running.value = false;
      if (reason == 'covered') {
        Navigator.of(host.context).push(
          MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('new route')),
          ),
        );
      }
      await tester.pumpAndSettle();
      expect(find.text('important'), findsOneWidget);
      await _advance(tester, 3);
      expect(find.text(_exitMessage), findsNothing);
    });
  }

  for (final disposed in [false, true]) {
    testWidgets(
      'pending account notice is omitted after ${disposed ? 'dispose' : 'logout'}',
      (tester) async {
        final host = await _mountAuth(tester);
        showSrSnack(
          host.context,
          'important',
          kind: SrSnackKind.warning,
          duration: const Duration(seconds: 3),
        );
        await tester.pumpAndSettle();
        _authNotice(host.service, 1, 'connected account notice');
        if (disposed) {
          host.leave();
        } else {
          host.service.state.value = const CommunityAuthState(
            CommunityAccountPhase.disconnected,
            noticeSerial: 1,
          );
        }
        await tester.pumpAndSettle();
        expect(find.text('important'), findsOneWidget);
        await _advance(tester, 3);
        expect(find.text('connected account notice'), findsNothing);
      },
    );
  }

  testWidgets(
    'coalescing one key preserves other keys, errors, and information order',
    (tester) async {
      final host = await _mountSync(tester);
      showSrSnack(
        host.context,
        'first error',
        kind: SrSnackKind.error,
        duration: const Duration(seconds: 1),
      );
      await tester.pumpAndSettle();
      showSrSnack(
        host.context,
        'old A',
        infoReplacementKey: 'A',
        duration: const Duration(seconds: 1),
      );
      showSrSnack(
        host.context,
        'other information',
        duration: const Duration(seconds: 1),
      );
      showSrSnack(
        host.context,
        'other key B',
        infoReplacementKey: 'B',
        duration: const Duration(seconds: 1),
      );
      showSrSnack(
        host.context,
        'second error',
        kind: SrSnackKind.error,
        duration: const Duration(seconds: 1),
      );
      showSrSnack(
        host.context,
        'latest A',
        infoReplacementKey: 'A',
        duration: const Duration(seconds: 1),
      );
      for (final text in [
        'second error',
        'latest A',
        'other information',
        'other key B',
      ]) {
        await _advance(tester, 1);
        expect(find.text(text), findsOneWidget);
        expect(find.text('old A'), findsNothing);
      }
    },
  );
}
