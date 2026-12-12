import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/models/report_sort.dart';
import 'package:safetyreport/providers/notification_history_provider.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/dashboard_screen.dart';
import 'package:safetyreport/screens/duplicate_management_screen.dart';
import 'package:safetyreport/screens/file_manager_screen.dart';
import 'package:safetyreport/screens/notifications_screen.dart';
import 'package:safetyreport/screens/report_list_screen.dart';
import 'package:safetyreport/screens/settings_screen.dart';
import 'package:safetyreport/screens/sharing_setup_screen.dart';
import 'package:safetyreport/screens/statistics_screen.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/file_manager_service.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/theme/app_theme.dart';
import 'package:safetyreport/widgets/report_detail_sheet.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../support/pump_until.dart';
import '../../support/ui_harness.dart';

typedef ScreenSnapshotPump =
    Future<void> Function(WidgetTester tester, Brightness brightness);

class ScreenSnapshotSpec {
  const ScreenSnapshotSpec(this.id, this.size, this.pump);

  final String id;
  final Size size;
  final ScreenSnapshotPump pump;
}

/// 기준 SHA 의 화면 9개 × 라이트·다크. 스냅샷은 이 순서와 크기를 그대로 쓴다.
final List<ScreenSnapshotSpec> screenSnapshotSpecs = [
  ScreenSnapshotSpec(
    'dashboard',
    const Size(360, 800),
    (tester, brightness) => _pumpDashboard(tester, brightness),
  ),
  ScreenSnapshotSpec(
    'report_list',
    const Size(360, 800),
    (tester, brightness) => _pumpReportList(tester, brightness),
  ),
  ScreenSnapshotSpec(
    'report_detail_sheet',
    const Size(360, 2600),
    (tester, brightness) => _pumpReportDetail(tester, brightness),
  ),
  ScreenSnapshotSpec(
    'duplicate_management',
    const Size(360, 800),
    (tester, brightness) => _pumpDuplicateManagement(tester, brightness),
  ),
  ScreenSnapshotSpec(
    'statistics',
    const Size(420, 800),
    (tester, brightness) => _pumpStatistics(tester, brightness),
  ),
  ScreenSnapshotSpec(
    'notifications',
    const Size(360, 800),
    (tester, brightness) => _pumpNotifications(tester, brightness),
  ),
  ScreenSnapshotSpec(
    'settings',
    const Size(412, 4000),
    (tester, brightness) => _pumpSettings(tester, brightness),
  ),
  ScreenSnapshotSpec(
    'file_manager',
    const Size(360, 800),
    (tester, brightness) => _pumpFileManager(tester, brightness),
  ),
  ScreenSnapshotSpec(
    'sharing_setup',
    const Size(360, 800),
    (tester, brightness) => _pumpSharingSetup(tester, brightness),
  ),
];

/// 시험용 임시 DB. 화면이 실제 저장소 경로를 쓰지 않게 한다.
Future<Directory> prepareSnapshotDatabase() async {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  final dir = Directory.systemTemp.createTempSync('sr-rbase6-db-');
  await databaseFactory.setDatabasesPath(dir.path);
  SharedPreferences.setMockInitialValues({
    AppPrefsKeys.appMode: 'standalone',
    AppPrefsKeys.standaloneUsername: 'user1',
  });
  // 화면 시험은 fake async 안에서 DB 를 연다. 미리 실제 async 로 열어 두지 않으면
  // 먼저 끝난 시험의 대기 Future 가 다음 시험에서 완료되지 않는다.
  await LocalDbService.db;
  return dir;
}

/// 화면이 부르는 플러그인 응답을 값이 고정된 가짜로 바꾼다(버전·권한).
void prepareSnapshotPlatform() {
  PackageInfo.setMockInitialValues(
    appName: 'safetyreport',
    packageName: 'com.fentanest.mysafetyreport',
    version: '2.8.0',
    buildNumber: '1',
    buildSignature: '',
  );
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(
        const MethodChannel('com.fentanest.mysafetyreport/permissions'),
        (_) async => false,
      );
}

Future<void> disposeSnapshotDatabase(Directory dir) async {
  try {
    await LocalDbService.closeDb().timeout(
      const Duration(seconds: 3),
      onTimeout: () {},
    );
  } catch (_) {}
  try {
    dir.deleteSync(recursive: true);
  } catch (_) {}
}

/// 화면을 그린 뒤 위젯 트리 순서대로 보이는 Text·Semantics 라벨·버튼 순서를 값으로 남긴다.
Map<String, Object?> captureSnapshot(WidgetTester tester) {
  final texts = <String>[];
  for (final element in find.byType(Text, skipOffstage: true).evaluate()) {
    final text = element.widget as Text;
    final value = text.data ?? text.textSpan?.toPlainText();
    if (value != null && value.trim().isNotEmpty) texts.add(value);
  }

  final semantics = <String>[];
  final handle = tester.ensureSemantics();
  try {
    for (final element in find.byType(Semantics, skipOffstage: true).evaluate()) {
      final properties = (element.widget as Semantics).properties;
      for (final value in [
        properties.label,
        properties.value,
        properties.hint,
        properties.tooltip,
      ]) {
        if (value != null && value.trim().isNotEmpty) semantics.add(value);
      }
    }
  } finally {
    handle.dispose();
  }

  final tooltips = <String>[];
  for (final element in find.byType(Tooltip, skipOffstage: true).evaluate()) {
    final message = (element.widget as Tooltip).message;
    if (message != null && message.trim().isNotEmpty) tooltips.add(message);
  }

  final buttons = <(Offset, String)>[];
  String textLabel(Widget widget) {
    final values = <String>[];
    for (final text in tester.widgetList<Text>(
      find.descendant(of: find.byWidget(widget), matching: find.byType(Text)),
    )) {
      final value = text.data ?? text.textSpan?.toPlainText();
      if (value != null && value.trim().isNotEmpty) values.add(value);
    }
    return values.join(' ');
  }

  for (final finder in [
    find.byType(FilledButton, skipOffstage: true),
    find.byType(TextButton, skipOffstage: true),
    find.byType(OutlinedButton, skipOffstage: true),
    find.byType(ElevatedButton, skipOffstage: true),
  ]) {
    for (final element in finder.evaluate()) {
      final render = element.renderObject;
      if (render is! RenderBox || !render.attached || !render.hasSize) continue;
      buttons.add((render.localToGlobal(Offset.zero), textLabel(element.widget)));
    }
  }
  for (final element in find.byType(IconButton, skipOffstage: true).evaluate()) {
    final button = element.widget as IconButton;
    final render = element.renderObject;
    if (render is! RenderBox || !render.attached || !render.hasSize) continue;
    buttons.add((render.localToGlobal(Offset.zero), button.tooltip ?? 'icon'));
  }

  buttons.sort((a, b) {
    final byY = a.$1.dy.compareTo(b.$1.dy);
    if (byY != 0) return byY;
    final byX = a.$1.dx.compareTo(b.$1.dx);
    if (byX != 0) return byX;
    return a.$2.compareTo(b.$2);
  });

  return {
    'texts': texts,
    'semantics': _unique(semantics),
    'tooltips': _unique(tooltips),
    'buttons': [for (final b in buttons) b.$2],
  };
}

List<String> _unique(List<String> values) {
  final seen = <String>{};
  final out = <String>[];
  for (final value in values) {
    if (seen.add(value)) out.add(value);
  }
  return out;
}

Future<void> pumpScreen(
  WidgetTester tester,
  Size size,
  Brightness brightness,
  Widget home, {
  ReportProvider? provider,
  NotificationHistoryProvider? history,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  final providers = <ChangeNotifierProvider>[
    if (provider != null)
      ChangeNotifierProvider<ReportProvider>.value(value: provider),
    if (history != null)
      ChangeNotifierProvider<NotificationHistoryProvider>.value(value: history),
  ];
  final app = MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: AppTheme.build(brightness),
    home: home,
  );
  await tester.pumpWidget(
    providers.isEmpty ? app : MultiProvider(providers: providers, child: app),
  );
  await tester.pump();
}

Future<void> resetScreen(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump();
}

class _StaticReportProvider extends ReportProvider {
  _StaticReportProvider({this.demo = false, this.username = 'user1'});

  final bool demo;
  final String username;

  @override
  AppMode get appMode => AppMode.standalone;
  @override
  bool get isStandaloneDemo => demo;
  @override
  String get standaloneUsername => username;
  @override
  bool get isLoading => false;
  @override
  Future<void> refreshAll() async {}
  @override
  Future<void> fetchSummary() async {}
  @override
  Future<void> refreshSummaryAndRecentAnswers() async {}
  @override
  List<Report> get recentAnswerReports => const [];
}

class _EmptyListProvider extends ReportProvider {
  @override
  AppMode get appMode => AppMode.server;

  @override
  Future<({List<Report> reports, int total})> readReportPage({
    String category = 'all',
    String scope = '',
    String? metric,
    String? missingAddress,
    String? answerYear,
    ReportFilter filter = const ReportFilter(),
    int page = 0,
    int pageSize = 200,
    bool Function()? isCancelled,
    bool excludeWithdraw = false,
    bool useRepresentativeRecords = false,
    ReportSort sort = ReportSort.defaults,
    bool groupPage = false,
    bool compact = false,
  }) async => (reports: <Report>[], total: 0);

  @override
  Future<void> fetchCategoryReports(String category) async {}

  @override
  Future<void> ensureCategoryReportsLoaded({bool forceRefresh = false}) async {}

  @override
  Future<void> fetchDuplicateReports() async {}
}

DashboardStats _dashboardStats() => DashboardStats(
  lastCrawlTime: '2026-09-22 08:10',
  total: 12345,
  acceptCount: 8000,
  partialCount: 1200,
  rejectCount: 2690,
  supplementCount: 0,
  processingCount: 455,
  completedCount: 11890,
  withdrawCount: 0,
  withdrawRawCount: 0,
  withdrawGraphCount: 0,
  tFineCount: 4321,
  tPenaltyCount: 2100,
  tRejectCount: 2690,
  tUnconfirmedCount: 0,
  recentAnswers: const [],
  watchlist: [
    _row(1, '처리중'),
    _row(2, '불수용'),
    _row(3, '수용'),
  ],
  watchlistTotal: 12,
);

Report _row(int i, String status) => Report(
  id: 'w$i',
  reportNumber: 'SPP-2609-00000$i',
  name: '감시 신고 $i — 어린이보호구역 중앙선 침범',
  date: '2026-09-2$i',
  responseDate: '',
  agency: '경기도남부경찰청 부천원미경찰서',
  manager: '홍길동',
  status: status,
  result: '',
  fineInfo: '',
  penaltyPoints: '',
  carNumber: '서울31바5845',
  law: '',
  location: '',
  occurrenceDate: '',
  occurrenceTime: '',
  reportContent: '',
  processContent: '',
);

Future<void> _pumpDashboard(WidgetTester tester, Brightness brightness) async {
  final provider = _DashboardProvider();
  addTearDown(provider.dispose);
  await pumpScreen(
    tester,
    const Size(360, 800),
    brightness,
    const DashboardScreen(),
    provider: provider,
  );
  await tester.pump(const Duration(milliseconds: 400));
  await pumpUntil(
    tester,
    () => find.text('마지막 동기화 확인 중…').evaluate().isEmpty,
    reason: 'dashboard sync time loaded',
  );
}

class _DashboardProvider extends _StaticReportProvider {
  @override
  DashboardStats? get stats => _dashboardStats();
}

Future<void> _pumpReportList(WidgetTester tester, Brightness brightness) async {
  final provider = _EmptyListProvider();
  addTearDown(provider.dispose);
  await pumpScreen(
    tester,
    const Size(360, 800),
    brightness,
    const ReportListScreen(),
    provider: provider,
  );
  await tester.pumpAndSettle();
}

Future<void> _pumpReportDetail(WidgetTester tester, Brightness brightness) async {
  final provider = _StaticReportProvider();
  addTearDown(provider.dispose);
  final report = longFieldReport(status: '수용');
  await pumpScreen(
    tester,
    const Size(360, 2600),
    brightness,
    Scaffold(body: ReportDetailSheet(report: report)),
    provider: provider,
  );
  await tester.pumpAndSettle();
}

Future<void> _pumpDuplicateManagement(
  WidgetTester tester,
  Brightness brightness,
) async {
  final provider = _StaticReportProvider();
  addTearDown(provider.dispose);
  await pumpScreen(
    tester,
    const Size(360, 800),
    brightness,
    const Scaffold(body: DuplicateManagementPanel()),
    provider: provider,
  );
  await pumpUntil(
    tester,
    () =>
        find.byType(CircularProgressIndicator).evaluate().isEmpty &&
        find.byType(LinearProgressIndicator).evaluate().isEmpty,
    reason: 'duplicate management loaded',
  );
}

Future<void> _pumpStatistics(WidgetTester tester, Brightness brightness) async {
  final provider = _StaticReportProvider();
  addTearDown(provider.dispose);
  await pumpScreen(
    tester,
    const Size(420, 800),
    brightness,
    const StatisticsScreen(),
    provider: provider,
  );
  await pumpUntil(
    tester,
    () => find.text('상세 통계').evaluate().isNotEmpty,
    reason: 'statistics loaded',
  );
  await tester.pump(const Duration(milliseconds: 200));
}

Future<void> _pumpNotifications(
  WidgetTester tester,
  Brightness brightness,
) async {
  final provider = _StaticReportProvider();
  final history = NotificationHistoryProvider();
  addTearDown(provider.dispose);
  addTearDown(history.dispose);
  await pumpScreen(
    tester,
    const Size(360, 800),
    brightness,
    const NotificationsScreen(),
    provider: provider,
    history: history,
  );
  await tester.pumpAndSettle();
}

Future<void> _pumpSettings(WidgetTester tester, Brightness brightness) async {
  final provider = _StaticReportProvider(demo: true, username: 'demo');
  addTearDown(provider.dispose);
  await pumpScreen(
    tester,
    const Size(412, 4000),
    brightness,
    const SettingsScreen(),
    provider: provider,
  );
  await tester.pumpAndSettle();
}

class _SnapshotFileSource extends FileManagerSource {
  _SnapshotFileSource(this.entries);

  final List<ManagedFile> entries;

  @override
  Future<FileInventory> scan() async => FileInventory(entries);

  @override
  Future<List<ManagedFile>> query(
    FileInventory inventory, {
    FileFolder? folder,
    String? parent,
    String search = '',
    FileSort sort = FileSort.recent,
    bool ascending = false,
  }) async => queryManagedFiles(
    entries,
    folder: folder,
    parent: parent,
    search: search,
    sort: sort,
    ascending: ascending,
  );
}

ManagedFile snapshotFile(String name, FileFolder folder, {int days = 0}) =>
    ManagedFile(
      path: '/fixture/$name',
      folder: folder,
      size: 4096,
      modified: DateTime(2026, 9, 22).subtract(Duration(days: days)),
    );

Future<void> _pumpFileManager(
  WidgetTester tester,
  Brightness brightness,
) async {
  await pumpScreen(
    tester,
    const Size(360, 800),
    brightness,
    FileManagerScreen(
      folder: FileFolder.raw,
      source: _SnapshotFileSource([
        snapshotFile('SPP-2609-0000001.json', FileFolder.raw),
      ]),
      reportLoader: (_) async => null,
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _pumpSharingSetup(
  WidgetTester tester,
  Brightness brightness,
) async {
  final provider = _StaticReportProvider();
  addTearDown(provider.dispose);
  final auth = CommunityAuthService();
  await pumpScreen(
    tester,
    const Size(360, 800),
    brightness,
    SharingSetupScreen(
      auth: auth,
      officialUsername: 'user1',
      openNormalSharing: true,
      recordConsent: (_) async {},
      dbOwner: () async => '12345',
      localDatasetId: () async => 'local-test',
    ),
    provider: provider,
  );
  await pumpUntil(
    tester,
    () => find.text('공유 설정 계속하기').evaluate().isNotEmpty,
    reason: 'sharing setup intro',
  );
}

/// 한 화면의 라이트·다크 캡처. 테마 순서는 [Brightness.values] 그대로다.
Future<Map<String, Object?>> captureScreenSpec(
  WidgetTester tester,
  ScreenSnapshotSpec spec,
) async {
  final themes = <String, Object?>{};
  for (final brightness in Brightness.values) {
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.standaloneUsername: 'user1',
    });
    await spec.pump(tester, brightness);
    themes[brightness.name] = captureSnapshot(tester);
    await resetScreen(tester);
  }
  return themes;
}

/// 기준 SHA 값 전체. 키: 화면 id → 테마 → 캡처.
Future<Map<String, Object?>> buildScreenSemanticsSnapshot(
  WidgetTester tester,
) async {
  final snapshot = <String, Object?>{};
  for (final spec in screenSnapshotSpecs) {
    snapshot[spec.id] = await captureScreenSpec(tester, spec);
  }
  return snapshot;
}

String encodeSnapshot(Map<String, Object?> snapshot) =>
    const JsonEncoder.withIndent('  ').convert(snapshot);
