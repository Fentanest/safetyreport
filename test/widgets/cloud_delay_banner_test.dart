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
}
