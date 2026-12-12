import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Report _report({
  String number = 'SPP-2609-0000001',
  String status = '수용',
  String agency = '예시 교통 담당 기관',
  String carNumber = '12가3456',
  String date = '2026-09-01',
}) => Report(
  id: number,
  reportNumber: number,
  name: '특성 시험 신고 $number',
  date: date,
  responseDate: '2026-09-10',
  agency: agency,
  manager: '담당자 가',
  status: status,
  result: '',
  fineInfo: '',
  penaltyPoints: '',
  carNumber: carNumber,
  law: '도로교통법',
  location: '서울 예시구',
  occurrenceDate: date,
  occurrenceTime: '08:10',
  reportContent: '',
  processContent: '',
  category: 'traffic',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dir = Directory.systemTemp.createTempSync('sr-rbase6-provider-');
    await databaseFactory.setDatabasesPath(dir.path);
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({
      'appMode': 'standalone',
      'standaloneUsername': 'fixture',
      'standalonePhoneNumber': 'fixture',
      'standaloneDemoMode': true,
    });
  });

  tearDownAll(() async {
    try {
      await LocalDbService.closeDb().timeout(
        const Duration(seconds: 5),
        onTimeout: () {},
      );
    } catch (_) {}
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {}
  });

  Future<ReportProvider> newProvider() async {
    final provider = ReportProvider();
    await provider.init();
    addTearDown(provider.dispose);
    return provider;
  }

  test('refreshAll 은 DB 쓰기 표시가 같으면 dataRevision 을 올리지 않는다', () async {
    final provider = await newProvider();
    expect(provider.appMode, AppMode.standalone);
    expect(provider.isConfigured, isTrue);
    expect(provider.dataRevision, 0);

    await provider.refreshAll();
    expect(provider.dataRevision, 1, reason: '첫 refreshAll 은 표시를 새로 잡는다');

    await provider.refreshAll();
    expect(provider.dataRevision, 1, reason: '같은 표시면 화면에 다시 읽으라고 알리지 않는다');

    await LocalDbService.setMeta('refactor_baseline_probe', '1');
    await provider.refreshAll();
    expect(provider.dataRevision, 2, reason: 'DB 쓰기가 있으면 올린다');

    await provider.refreshAll();
    expect(provider.dataRevision, 2);
  });

  test('필터를 걸고 지우면 값이 그대로이고 바뀔 때만 알린다', () async {
    final provider = await newProvider();
    var notifications = 0;
    provider.addListener(() => notifications++);

    const filter = ReportFilter(
      agency: '예시 교통 담당 기관',
      statuses: ['수용'],
      carNumber: '12가',
    );
    provider.setFilter(filter);
    expect(provider.filter, filter);
    expect(notifications, 1);

    provider.setFilter(filter);
    expect(notifications, 1, reason: '같은 조건을 다시 걸면 알리지 않는다');

    final accepted = _report(number: 'A');
    final rejected = _report(number: 'B', status: '불수용');
    final otherAgency = _report(
      number: 'C',
      agency: '다른 기관',
      status: '수용',
    );
    expect(provider.applyFilterToReports([accepted, rejected, otherAgency]), [
      accepted,
    ]);
    expect(provider.matchesFilter(accepted), isTrue);
    expect(provider.matchesFilter(rejected), isFalse);

    provider.clearFilter();
    expect(provider.filter, const ReportFilter());
    expect(notifications, 2);
    expect(
      provider.applyFilterToReports([accepted, rejected, otherAgency]).length,
      3,
    );

    provider.clearFilter();
    expect(notifications, 2, reason: '이미 빈 조건이면 알리지 않는다');
  });

  test('취하 제외·대표건 토글은 저장되고 자료 범위가 바뀔 때만 epoch 를 올린다', () async {
    final provider = await newProvider();
    expect(provider.excludeWithdraw, isTrue);
    expect(provider.useRepresentativeRecords, isTrue);
    final initialEpoch = provider.datasetEpoch;

    await provider.setStandaloneFilter(excludeWithdraw: false);
    expect(provider.excludeWithdraw, isFalse);
    expect(provider.useRepresentativeRecords, isTrue);
    expect(provider.datasetEpoch, initialEpoch + 1);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool('standaloneExcludeWithdraw'), isFalse);
    expect(prefs.getBool('standaloneUseRepresentativeRecords') ?? true, isTrue);

    await provider.setStandaloneFilter(excludeWithdraw: false);
    expect(
      provider.datasetEpoch,
      initialEpoch + 1,
      reason: '같은 값을 다시 저장하면 자료 범위가 바뀌지 않는다',
    );

    await provider.setStandaloneFilter(useRepresentativeRecords: false);
    expect(provider.useRepresentativeRecords, isFalse);
    expect(provider.datasetEpoch, initialEpoch + 2);
    expect(prefs.getBool('standaloneUseRepresentativeRecords'), isFalse);

    await provider.setStandaloneFilter(
      excludeWithdraw: true,
      useRepresentativeRecords: true,
    );
    expect(provider.excludeWithdraw, isTrue);
    expect(provider.useRepresentativeRecords, isTrue);
    expect(provider.datasetEpoch, initialEpoch + 3);
  });
}
