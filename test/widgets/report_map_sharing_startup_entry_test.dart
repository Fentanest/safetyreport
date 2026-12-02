import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/models/report_map.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/report_map_screen.dart';
import 'package:safetyreport/screens/sharing_setup_screen.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/theme/app_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../community/fake_account.dart';

class _StandaloneProvider extends ReportProvider {
  @override
  AppMode get appMode => AppMode.standalone;
}

class _NoLocation extends ReportMapLocationGateway {
  const _NoLocation();

  @override
  Future<bool> isPermissionGranted() async => false;

  @override
  Future<bool> isServiceEnabled() async => false;
}

class _BlankTiles extends TileProvider {
  @override
  ImageProvider getImage(
    TileCoordinates coordinates,
    TileLayer layer,
  ) => MemoryImage(
    base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==',
    ),
  );
}

void main() {
  testWidgets('failed sharing startup opens the real setup route', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final auth = StubAuthService()
      ..setPhase(CommunityAccountPhase.disconnected);
    final gate = CommunityGate(
      auth: auth,
      appMode: () => 'standalone',
      configStatus: () => 'ok',
      sharingStartup: SharingStartupPhase.waitingForWorker,
    );
    addTearDown(gate.dispose);
    tester.view.physicalSize = const Size(420, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<ReportProvider>(
            create: (_) => _StandaloneProvider(),
          ),
          ChangeNotifierProvider<CommunityGate>.value(value: gate),
        ],
        child: MaterialApp(
          theme: AppTheme.build(Brightness.light),
          home: ReportMapScreen(
            locationGateway: const _NoLocation(),
            tileProvider: _BlankTiles(),
            payloadLoader:
                ({
                  bounds,
                  required zoom,
                  year,
                  required category,
                  required pinBasis,
                }) async => const ReportMapPayload(
                  points: [],
                  meta: ReportMapMeta(
                    availableYears: [],
                    currentYear: 'all',
                    selectedCategory: 'all',
                    dedupeMode: 'raw',
                    totalReports: 0,
                    geocodedReports: 0,
                    missingReports: 0,
                    addressGroups: 0,
                    agencyCount: 0,
                  ),
                ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('공유 설정으로 이동'), findsNothing);

    gate.publishSharingStartup(SharingStartupPhase.unavailable);
    await tester.pumpAndSettle();
    final entry = find.widgetWithText(TextButton, '공유 설정으로 이동');
    expect(entry, findsOneWidget);
    await tester.tap(entry);
    await tester.pumpAndSettle();
    expect(find.byType(SharingSetupScreen), findsOneWidget);
  });
}
