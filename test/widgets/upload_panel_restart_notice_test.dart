// D274 R2: the upload panel shows the "공유 새로 시작" notice from the restart service state (and nothing otherwise).
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/sharing_recovery_texts.dart';
import 'package:safetyreport/community/sharing_restart_service.dart';
import 'package:safetyreport/community/sharing_restart_state.dart';
import 'package:safetyreport/services/sharing_restart_judge.dart';
import 'package:safetyreport/services/sharing_restart_native.dart';
import 'package:safetyreport/widgets/community_upload_panel.dart';

Future<CommunityPanelData> _data({
  CommunityServerUploadClient? serverClient,
}) async => const CommunityPanelData(clientMode: true, rawBackfill: null);

class _Native implements SharingRestartNative {
  @override
  Future<NativeRestartEligibility> eligibility() async =>
      const NativeEligibilityUnreadable(SharingRestartRefusal.portMissing);
  @override
  Future<void> claim() async {}
  @override
  Future<void> begin({
    required String id,
    required String communityKey,
    required List<String> sharedFiles,
  }) async {}
  @override
  Future<void> sweepTemporaryCopies() async {}
}

void main() {
  Future<SharingRestartService> pump(
    WidgetTester tester,
    CommunityRestartState? state,
  ) async {
    final service = SharingRestartService(
      native: _Native(),
      readFacts: () async => throw StateError('not used'),
      android: true,
    )..state.value = state;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: CommunityUploadPanelHost(
              sharing: const UploadPanelSharingUnavailable(),
              loader: _data,
              restart: service,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return service;
  }

  testWidgets('offered state shows the restart button above the panel', (
    tester,
  ) async {
    await pump(
      tester,
      const CommunityRestartOffered(SharingRestartVerdict.unboundDamage),
    );
    expect(find.text('공유 새로 시작'), findsOneWidget);
  });

  testWidgets('no state draws nothing; a later state appears', (tester) async {
    final service = await pump(tester, null);
    expect(find.text('공유 새로 시작'), findsNothing);
    expect(find.text(controlUnverifiableText), findsNothing);
    service.state.value = const CommunityRestartRequestUnreadable();
    await tester.pumpAndSettle();
    expect(find.text(controlUnverifiableText), findsOneWidget);
  });
}
