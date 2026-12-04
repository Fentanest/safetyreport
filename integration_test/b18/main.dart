// Standalone, offline Android fixture. Launch with the B18 debug variant.
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/crawl_screen.dart';
import 'package:safetyreport/services/app_exit.dart';
import 'package:safetyreport/services/bundled_sqlite.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/maintenance_service.dart';
import 'package:safetyreport/services/owned_control_disposal.dart';
import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:safetyreport/theme/app_theme.dart';
import 'package:safetyreport/widgets/app_exit_cleanup_overlay.dart';
import 'package:safetyreport/widgets/sr_snack_bar.dart';

import 'p2_cases.dart';
import 'p3_cases.dart';
import 'supplement_fixture.dart';

const _marker = 'SR_B18_DART_V1';
const _package = 'com.fentanest.mysafetyreport.b18gate';
const _channel = MethodChannel('com.fentanest.mysafetyreport/b18_fixture');

void _record(String observation) =>
    debugPrint('$_marker pid=$pid $observation');

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (!Platform.isAndroid ||
      (await PackageInfo.fromPlatform()).packageName != _package) {
    throw StateError('B18 requires the isolated Android package');
  }
  try {
    await b18CheckWorkManager();
    final coldCase = await b18ColdCase();
    if (b18UsesProductMain(coldCase)) {
      await b18RunProductMain(coldCase!);
      return;
    }
    await BundledSqlite.initialize();
    runApp(
      MaterialApp(
        theme: AppTheme.light(),
        home: B18StageTwo(coldCase: coldCase, openStageOne: _openStageOne),
      ),
    );
    _record('B18 menu ready');
  } catch (error) {
    _record('fixture startup failed: ${error.runtimeType}');
    runApp(
      const MaterialApp(
        home: Scaffold(body: Center(child: Text('B18 합성 저장소 준비 실패'))),
      ),
    );
    rethrow;
  }
}

Future<void> _openStageOne() async {
  LocalDbService.currentKakaoId = () async => '910001';
  await LocalDbService.setMeta(LocalDbService.kakaoMemberMetaKey, '910001');
  final fixtures = await B18Cases.open();
  runApp(B18App(fixtures: fixtures));
  _record('offline fixture ready');
}

class _FixtureProvider extends ReportProvider {
  @override
  AppMode get appMode => AppMode.standalone;
}

enum SyncCase { openFailure, lease }

class B18Cases {
  B18Cases(this.store);

  static Future<B18Cases> open() async {
    await saveSupplementFixture(completed: false);
    final cases = B18Cases(await CommunityStore.open());
    SyncEngine.openCommunityStoreForTest = cases.openStore;
    SyncEngine.projectNamespaceForTest = 'b18-synthetic';
    SyncEngine.backfillForTest = () async => const PhotoBackfillResult();
    StandaloneApiService.listForTest = cases.emptyResponse;
    return cases;
  }

  static const _lease = 'personal_sync';
  static const _owner = 'b18-competing-owner';
  final CommunityStore store;
  bool _failNextOpen = false;
  int _listReads = 0;
  int _completed = 0;

  Future<CommunityStore> openStore() async {
    if (_failNextOpen) {
      _failNextOpen = false;
      _record('store open failure injected');
      throw const FileSystemException('B18 synthetic storage open failure');
    }
    return store;
  }

  Future<Map<String, dynamic>> emptyResponse(int from, int to) async {
    _record('synthetic list read ${++_listReads}');
    return {'totalCnt': 0, 'result': <Object>[]};
  }

  Future<void> arm(SyncCase selected) async {
    await release();
    _failNextOpen = selected == SyncCase.openFailure;
    if (selected == SyncCase.lease &&
        !await store.acquireLease(_lease, _owner, const Duration(minutes: 5))) {
      throw StateError('B18 could not acquire the competing SQLite lease');
    }
    _listReads = 0;
    _completed = 0;
    _record('sync case armed ${selected.name}');
  }

  Future<void> release() async {
    _failNextOpen = false;
    await store.releaseLease(_lease, _owner);
  }

  Future<int> syncRequests() async =>
      (await _channel.invokeMethod<int>('syncStartRequests'))!;

  void observe(SyncEvent event) {
    if (event.type == SyncEventType.done) _completed++;
  }

  Future<String> snapshot(int initialRequests) async {
    final requests = await syncRequests() - initialRequests;
    final result =
        '목록 요청 $_listReads / FGS 요청 $requests / 완료 $_completed / '
        '실행 ${SyncEngine.isRunning ? '중' : '아님'}';
    _record(
      'sync snapshot list=$_listReads fgs=$requests done=$_completed '
      'running=${SyncEngine.isRunning}',
    );
    return result;
  }
}

class B18App extends StatefulWidget {
  const B18App({super.key, required this.fixtures});
  final B18Cases fixtures;

  @override
  State<B18App> createState() => _B18AppState();
}

class _B18AppState extends State<B18App> {
  final _snacks = SrSnackOwner();
  final _provider = _FixtureProvider();

  @override
  void dispose() {
    _snacks.dispose();
    _provider.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      ChangeNotifierProvider<ReportProvider>.value(
        value: _provider,
        child: MaterialApp(
          theme: AppTheme.light(),
          builder: (context, child) => SrSnackHost(
            owner: _snacks,
            child: AppExitCleanupOverlay(child: child!),
          ),
          home: _Home(fixtures: widget.fixtures),
        ),
      );
}

class _Home extends StatefulWidget {
  const _Home({required this.fixtures});
  final B18Cases fixtures;

  @override
  State<_Home> createState() => _HomeState();
}

class _HomeState extends State<_Home> {
  bool _exitArmed = false;
  bool _openedReport = false;
  bool _working = false;
  late Future<Report> _report = readSupplementFixture();

  void _armExit() {
    setState(() => _exitArmed = true);
    final originalDisposal = AppExit.ownedControlDisposal;
    AppExit.ownedControlDisposal = (onStage) {
      AppExit.ownedControlDisposal = originalDisposal;
      final completion = Completer<bool>();
      void watchChoice() {
        final stage = AppExit.cleanup.value;
        if (stage == AppExitCleanup.blocked) return;
        AppExit.cleanup.removeListener(watchChoice);
        _record('exit choice: ${stage == null ? 'continue' : 'retry'}');
        unawaited(
          Future<void>.delayed(const Duration(seconds: 2), () {
            _record('injected completion released');
            completion.complete(true);
          }),
        );
      }

      onStage(OwnedControlDisposalStage.blocked);
      AppExit.cleanup.addListener(watchChoice);
      _record('exit cleanup blocked');
      return completion.future;
    };
  }

  Future<void> _openSync(SyncCase scenario) async {
    setState(() => _working = true);
    try {
      await widget.fixtures.arm(scenario);
      final requests = await widget.fixtures.syncRequests();
      if (!mounted) return;
      await Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (context) => _SyncFixture(
            fixtures: widget.fixtures,
            initialRequests: requests,
            scenario: scenario,
          ),
        ),
      );
    } finally {
      await widget.fixtures.release();
      if (mounted) setState(() => _working = false);
    }
  }

  void _overlapNotices() {
    final messenger = ScaffoldMessenger.of(context);
    showSrSnackOn(
      messenger,
      '합성 계정 안내',
      duration: const Duration(seconds: 9),
      action: SnackBarAction(
        label: '확인',
        onPressed: () => _record('synthetic notice action used'),
      ),
      infoReplacementKey: 'b18-account',
    );
    for (final number in [1, 2]) {
      showSrSnackOn(
        messenger,
        '합성 오류 $number',
        kind: SrSnackKind.error,
        duration: const Duration(seconds: 4),
      );
    }
    _record('synthetic information and two errors enqueued');
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_exitArmed,
    onPopInvokedWithResult: (didPop, _) {
      if (!didPop && _exitArmed) unawaited(AppExit.closeThenPop());
    },
    child: Scaffold(
      appBar: AppBar(title: const Text('B18 오프라인 시험')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          FilledButton(
            onPressed: _exitArmed ? null : _armExit,
            child: Text(_exitArmed ? 'Android 뒤로가기로 종료 시험' : '종료 정리 막힘 준비'),
          ),
          OutlinedButton(
            onPressed: _working ? null : () => _openSync(SyncCase.openFailure),
            child: const Text('동기화 저장소 열기 실패'),
          ),
          OutlinedButton(
            onPressed: _working ? null : () => _openSync(SyncCase.lease),
            child: const Text('동기화 경쟁 SQLite lease'),
          ),
          OutlinedButton(
            onPressed: _overlapNotices,
            child: const Text('합성 정보와 오류 알림 겹침'),
          ),
          FutureBuilder<Report>(
            future: _report,
            builder: (context, snapshot) {
              if (snapshot.hasError) return const Text('합성 신고 검산 실패');
              final report = snapshot.data;
              if (report == null) return const CircularProgressIndicator();
              final status = report.status == '처리중' ? '처리 중' : report.status;
              return Column(
                children: [
                  ListTile(
                    title: Text('합성 신고 ${report.id}'),
                    subtitle: Text(
                      '$status · 미응답 ${report.supplementOpen ? 'Y' : 'N'}',
                    ),
                    onTap: () {
                      setState(() => _openedReport = !_openedReport);
                      _record('synthetic report toggled open=$_openedReport');
                    },
                  ),
                  if (_openedReport)
                    Text(
                      '${report.supplementPhotos}\n${report.supplementFiles}',
                    ),
                  TextButton(
                    onPressed: () => setState(() {
                      _report = saveSupplementFixture(
                        completed: report.supplementOpen,
                      );
                    }),
                    child: Text(
                      report.supplementOpen
                          ? '합성 보완 완료 자료 적용'
                          : '합성 보완 요청 자료 다시 적용',
                    ),
                  ),
                ],
              );
            },
          ),
        ],
      ),
    ),
  );
}

class _SyncFixture extends StatefulWidget {
  const _SyncFixture({
    required this.fixtures,
    required this.initialRequests,
    required this.scenario,
  });

  final B18Cases fixtures;
  final int initialRequests;
  final SyncCase scenario;

  @override
  State<_SyncFixture> createState() => _SyncFixtureState();
}

class _SyncFixtureState extends State<_SyncFixture> {
  late final StreamSubscription<SyncEvent> _events;
  String _snapshot = '';

  @override
  void initState() {
    super.initState();
    _events = SyncEngine.events.listen(widget.fixtures.observe);
  }

  @override
  void dispose() {
    unawaited(_events.cancel());
    super.dispose();
  }

  Future<void> _snapshotCounts() async {
    final result = await widget.fixtures.snapshot(widget.initialRequests);
    if (mounted) setState(() => _snapshot = result);
  }

  @override
  Widget build(BuildContext context) => SafeArea(
    child: Column(
      children: [
        Material(
          child: Wrap(
            children: [
              TextButton(
                onPressed: _snapshotCounts,
                child: const Text('요청·완료 횟수 확인'),
              ),
              if (widget.scenario == SyncCase.lease)
                TextButton(
                  onPressed: widget.fixtures.release,
                  child: const Text('경쟁 lease 해제'),
                ),
            ],
          ),
        ),
        if (_snapshot.isNotEmpty) Material(child: Text(_snapshot)),
        const Expanded(child: CrawlScreen()),
      ],
    ),
  );
}
