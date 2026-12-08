import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/widgets/cloud_delay_banner.dart';

import '../community/fake_account.dart';

class DelayGate extends CommunityGate {
  DelayGate(this.pending)
    : super(config: testAuthConfig(), auth: StubAuthService());
  final int pending;
  @override
  bool get rateLimited => limited;
  bool limited = false;
  @override
  GateState get state =>
      const GateState(state: 'cloud_unavailable', canEnter: false);
  @override
  bool get writerConnectionDelayed => false;
  @override
  DateTime get nextCloudAttempt =>
      DateTime.now().add(const Duration(minutes: 5));
  @override
  Future<int> pendingUploads() async => pending;
}

/// 숨김·표시 여부를 직접 정하고 몇 번 조회했는지 세는 게이트(이슈 159).
class CountingGate extends CommunityGate {
  CountingGate({this.gateState = 'ok', this.delayed = false})
    : super(config: testAuthConfig(), auth: StubAuthService());
  final String gateState;
  final bool delayed;
  int pendingCalls = 0;
  @override
  GateState get state => GateState(state: gateState, canEnter: false);
  @override
  bool get writerConnectionDelayed => delayed;
  @override
  bool get rateLimited => false;
  @override
  DateTime get nextCloudAttempt =>
      DateTime.now().add(const Duration(minutes: 5));
  @override
  Future<int> pendingUploads() async {
    pendingCalls++;
    return 0;
  }
}

/// 조회가 끝나지 않는 동안 겹쳐 부르지 않는지 보는 게이트(이슈 159).
class SlowPendingGate extends CommunityGate {
  SlowPendingGate(this.completer)
    : super(config: testAuthConfig(), auth: StubAuthService());
  final Completer<int> completer;
  int pendingCalls = 0;
  @override
  GateState get state =>
      const GateState(state: 'cloud_unavailable', canEnter: false);
  @override
  bool get writerConnectionDelayed => false;
  @override
  bool get rateLimited => false;
  @override
  DateTime get nextCloudAttempt =>
      DateTime.now().add(const Duration(minutes: 5));
  @override
  Future<int> pendingUploads() {
    pendingCalls++;
    return completer.future;
  }
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    setUpSecureStorage();
  });
  testWidgets(
    '429 wait describes a temporary sharing check, never a connection failure',
    (tester) async {
      final gate = DelayGate(2)..limited = true;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: CloudDelayBanner(gate: gate)),
        ),
      );
      await tester.pump();
      expect(find.text('잠시 뒤 공유 상태를 다시 확인해요.'), findsOneWidget);
      expect(find.textContaining('서버에 연결하지 못했어요'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      gate.dispose();
    },
  );
  for (final pending in [0, 2]) {
    testWidgets(
      'connection notice displays only the current unsent count: $pending',
      (tester) async {
        final gate = DelayGate(pending);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: CloudDelayBanner(gate: gate)),
          ),
        );
        await tester.pump();
        expect(find.textContaining('서버에 연결하지 못했어요.'), findsOneWidget);
        expect(find.textContaining('뒤 다시 확인해요.'), findsOneWidget);
        if (pending == 0) {
          expect(find.textContaining('연결되면 공유 상태를 다시 확인해요.'), findsOneWidget);
          expect(find.textContaining('공유 대기 없음'), findsNothing);
          expect(find.textContaining('아직 못 보낸 신고'), findsNothing);
        } else {
          expect(find.textContaining('아직 못 보낸 신고 2건'), findsOneWidget);
        }
        await tester.pumpWidget(const SizedBox.shrink());
        gate.dispose();
      },
    );
  }

  testWidgets(
    'a hidden banner never asks for pending uploads (이슈 159)',
    (tester) async {
      final gate = CountingGate(gateState: 'ok');
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: CloudDelayBanner(gate: gate)),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 15));
      // 옛 코드는 숨겨진 상태에서도 5초마다 community.db 를 읽었다.
      expect(gate.pendingCalls, 0);
      await tester.pumpWidget(const SizedBox.shrink());
      gate.dispose();
    },
  );

  testWidgets(
    'an in-flight pending read is not overlapped by the periodic tick (이슈 159)',
    (tester) async {
      final completer = Completer<int>();
      final gate = SlowPendingGate(completer);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: CloudDelayBanner(gate: gate)),
        ),
      );
      await tester.pump();
      expect(gate.pendingCalls, 1);
      // 15초(주기 3회) 동안 이전 조회가 끝나지 않았으므로 겹쳐 부르지 않는다.
      await tester.pump(const Duration(seconds: 15));
      expect(gate.pendingCalls, 1);
      completer.complete(2);
      await tester.pump();
      await tester.pump();
      expect(find.textContaining('아직 못 보낸 신고 2건'), findsOneWidget);
      // 완료 뒤 다음 5초 틱에서 정상 재조회한다.
      await tester.pump(const Duration(seconds: 5));
      expect(gate.pendingCalls, 2);
      await tester.pumpWidget(const SizedBox.shrink());
      gate.dispose();
    },
  );
}
