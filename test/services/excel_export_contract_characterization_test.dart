import 'dart:io';

import 'package:excel/excel.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/services/db_export_location.dart';
import 'package:safetyreport/services/excel_export_service.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

// 엑셀 내보내기의 시트·열·행 값과 저장 위치 처리를 값으로 고정한다.
// 확정 과태료(`범칙금_과태료`)와 추정 금액(`추정 금액`·`추정 근거`)은 서로 다른 열이며 섞지 않는다.

class _TempPaths extends PathProviderPlatform {
  _TempPaths(this.root);
  final String root;
  @override
  Future<String?> getTemporaryPath() async => root;
}

const _trafficHeaders = [
  'ID',
  '상태',
  '신고번호',
  '신고명',
  '신고일',
  '처리상태',
  '차량번호',
  '위반법규',
  '범칙금_과태료',
  '벌점',
  '처리기관',
  '담당자',
  '답변일',
  '발생일자',
  '발생시각',
  '위반장소',
  '종결여부',
  '신고내용',
  '처리내용',
  '지도',
  '만족도조사여부',
  '별점',
  '별점사유',
  '추정 금액',
  '추정 근거',
  '감시목록',
];

const _parkingHeaders = [
  'ID',
  '상태',
  '신고번호',
  '신고명',
  '신고일',
  '처리상태',
  '차량번호',
  '위반법규',
  '범칙금_과태료',
  '벌점',
  '처리기관',
  '담당자',
  '답변일',
  '발생일자',
  '발생시각',
  '위반장소',
  '종결여부',
  '신고내용',
  '처리내용',
  '지도',
  '첨부사진1',
  '첨부사진2',
  '첨부파일1',
  '만족도조사여부',
  '별점',
  '별점사유',
  '추정 금액',
  '추정 근거',
  '보완_첨부사진',
  '보완_첨부파일',
  '감시목록',
];

List<String> _rowValues(Sheet sheet, int rowIndex) => [
  for (var col = 0; col < sheet.maxColumns; col++)
    sheet
            .cell(CellIndex.indexByColumnRow(
              columnIndex: col,
              rowIndex: rowIndex,
            ))
            .value
            ?.toString() ??
        '',
];

Future<void> _seed() async {
  final d = await LocalDbService.db;
  final batch = d.batch();
  batch.insert('reports', {
    'ID': 'A0001',
    'category': 'traffic',
    '신고번호': 'SPP-2026-0000001',
    '상태': '답변완료',
    '신고명': '신호위반',
    '신고일': '2026-03-01',
    '처리상태': '수용',
    '차량번호': '12가3456',
    '위반법규': '도로교통법 제5조',
    '범칙금_과태료': '범칙금: 40,000원',
    '벌점': '벌점: 15점',
    '처리기관': '서울강서경찰서',
    '담당자': '홍길동',
    '답변일': '2026-03-05',
    '신고내용': '신고 내용',
    '처리내용': '범칙금 40,000원, 벌점 15점 부과',
    '만족도조사여부': '참여 완료',
    '별점': 4,
    '별점사유': '친절해요',
  });
  batch.insert('reports', {
    'ID': 'B0001',
    'category': 'parking',
    '신고번호': 'SPP-2026-0000002',
    '상태': '답변완료',
    '신고명': '소화전',
    '신고일': '2026-03-02',
    '처리상태': '수용',
    '차량번호': '34나5678',
    '위반법규': '도로교통법 제32조',
    '범칙금_과태료': '과태료: 40,000원',
    '처리기관': '부천시청',
    '답변일': '2026-03-04',
    '신고내용': '주차',
    '처리내용': '과태료 40,000원 부과',
    '첨부사진': 'https://example.test/p1.jpg\nhttps://example.test/p2.jpg',
    '첨부파일': 'https://example.test/v1.mp4',
    '만족도조사여부': '참여 가능',
  });
  batch.insert('reports', {
    'ID': 'B0002',
    'category': 'parking',
    '신고번호': 'SPP-2026-0000004',
    '상태': '답변완료',
    '처리상태': '수용',
    '신고명': '소화전',
    '신고일': '2026-03-03',
    '차량번호': '12가3456',
    'entry_value': '불법주정차신고',
    '범칙금_과태료': '과태료: 미확인',
    '보완_첨부사진': 'https://example.test/s1.jpg',
    '보완_첨부파일': 'https://example.test/s1.pdf',
  });
  batch.insert('reports', {
    'ID': 'C0001',
    'category': 'other',
    '신고번호': 'SPP-2026-0000003',
    '처리상태': '취하',
    '범칙금_과태료': '',
  });
  await batch.commit(noResult: true);
  await LocalDbService.setWatchlistNumbers({'SPP-2026-0000001'});
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dbDir;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dbDir = Directory.systemTemp.createTempSync('sr_excel_contract_');
    await databaseFactory.setDatabasesPath(dbDir.path);
    SharedPreferences.setMockInitialValues({});
    await LocalDbService.closeDb();
    await deleteDatabase(await LocalDbService.getDbPath());
    await _seed();
  });

  tearDownAll(() async {
    await LocalDbService.closeDb();
    dbDir.deleteSync(recursive: true);
  });

  test('시트 이름과 순서, 시트별 열 이름과 순서를 그대로 만든다', () async {
    expect(ExcelExportService.sheets, [
      ('traffic', '교통위반'),
      ('parking', '주정차위반'),
      ('safety', '안전신고'),
      ('living', '생활불편'),
      ('other', '기타'),
    ]);
    final book = Excel.decodeBytes(
      await ExcelExportService.buildWorkbookBytes(excludeWithdraw: false),
    );
    expect(book.tables.keys.toList(), [
      '교통위반',
      '주정차위반',
      '안전신고',
      '생활불편',
      '기타',
    ]);
    expect(_rowValues(book.tables['교통위반']!, 0), _trafficHeaders);
    expect(_rowValues(book.tables['주정차위반']!, 0), _parkingHeaders);
    for (final name in ['안전신고', '생활불편', '기타']) {
      expect(
        _rowValues(book.tables[name]!, 0),
        _trafficHeaders,
        reason: '$name 열',
      );
    }
    expect(book.tables['안전신고']!.maxRows, 1);
  });

  test('확정 과태료와 추정 과태료를 서로 다른 열에 둔다', () async {
    final book = Excel.decodeBytes(
      await ExcelExportService.buildWorkbookBytes(excludeWithdraw: false),
    );
    final headers = _rowValues(book.tables['주정차위반']!, 0);
    expect(headers.where((h) => h.contains('과태료')), ['범칙금_과태료']);
    expect(headers.where((h) => h.contains('추정')), ['추정 금액', '추정 근거']);
    expect(headers.indexOf('추정 금액'), 26);
    expect(headers.indexOf('감시목록'), 30);

    final unknown = _rowValues(book.tables['주정차위반']!, 1);
    expect(unknown.last, 'N');
    expect(unknown[headers.indexOf('ID')], 'B0002');
    expect(unknown[headers.indexOf('범칙금_과태료')], '과태료: 미확인');
    expect(unknown[headers.indexOf('추정 금액')], '40000');
    expect(
      unknown[headers.indexOf('추정 근거')],
      '도로교통법 시행령 별표6 제6호(주정차) · 승용등',
    );
    expect(unknown[headers.indexOf('보완_첨부사진')], 'https://example.test/s1.jpg');
    expect(unknown[headers.indexOf('보완_첨부파일')], 'https://example.test/s1.pdf');

    final confirmed = _rowValues(book.tables['주정차위반']!, 2);
    expect(confirmed[headers.indexOf('ID')], 'B0001');
    expect(confirmed[headers.indexOf('범칙금_과태료')], '과태료: 40,000원');
    // 확정 금액이 있는 신고는 추정 열을 비워 둔다(추정 열로 옮겨 적지 않는다).
    expect(confirmed[headers.indexOf('추정 금액')], '');
    expect(confirmed[headers.indexOf('추정 근거')], '');
    expect(confirmed[headers.indexOf('보완_첨부사진')], '');
    expect(confirmed[headers.indexOf('보완_첨부파일')], '');
  });

  test('행 값은 신고 순서대로 쓰고 첨부는 열마다 하나씩 나눈다', () async {
    final book = Excel.decodeBytes(
      await ExcelExportService.buildWorkbookBytes(excludeWithdraw: false),
    );
    expect(_rowValues(book.tables['교통위반']!, 1), [
      'A0001',
      '답변완료',
      'SPP-2026-0000001',
      '신호위반',
      '2026-03-01',
      '수용',
      '12가3456',
      '도로교통법 제5조',
      '범칙금: 40,000원',
      '벌점: 15점',
      '서울강서경찰서',
      '홍길동',
      '2026-03-05',
      '',
      '',
      '',
      'N',
      '신고 내용',
      '범칙금 40,000원, 벌점 15점 부과',
      '',
      '참여 완료',
      '4',
      '친절해요',
      '',
      '',
      'Y',
    ]);
    final parking = book.tables['주정차위반']!;
    final headers = _rowValues(parking, 0);
    final confirmed = _rowValues(parking, 2);
    expect(confirmed.sublist(20, 23), [
      'https://example.test/p1.jpg',
      'https://example.test/p2.jpg',
      'https://example.test/v1.mp4',
    ]);
    expect(headers.sublist(20, 23), ['첨부사진1', '첨부사진2', '첨부파일1']);
    final unknown = _rowValues(parking, 1);
    expect(unknown.sublist(20, 23), ['', '', '']);
  });

  test('취하 제외 옵션은 취하 신고만 빼고 시트는 그대로 둔다', () async {
    final book = Excel.decodeBytes(
      await ExcelExportService.buildWorkbookBytes(excludeWithdraw: true),
    );
    expect(book.tables.keys.toList(), [
      '교통위반',
      '주정차위반',
      '안전신고',
      '생활불편',
      '기타',
    ]);
    expect(book.tables['기타']!.maxRows, 1);
    expect(book.tables['교통위반']!.maxRows, 2);
  });

  group('파일 저장', () {
    late Directory out;
    setUp(() => out = Directory.systemTemp.createTempSync('sr_excel_out_'));
    tearDown(() => out.deleteSync(recursive: true));

    test('저장 파일 이름은 안전신문고_yyyyMMdd_HHmmss.xlsx 하나다', () async {
      expect(
        ExcelExportService.fileNameFor(DateTime(2026, 10, 4, 9, 8, 7)),
        '안전신문고_20261004_090807.xlsx',
      );
      final progress = <ExcelExportProgress>[];
      final file = await ExcelExportService.exportToDirectory(
        out,
        excludeWithdraw: false,
        onProgress: progress.add,
        clock: () => DateTime(2026, 10, 4, 9, 8, 7),
      );
      expect(file.path, '${out.path}/안전신문고_20261004_090807.xlsx');
      expect(
        out.listSync().whereType<File>().map((e) => e.path.split('/').last),
        ['안전신문고_20261004_090807.xlsx'],
      );
      expect(progress.map((p) => p.phase).toSet(), {
        ExcelExportPhase.reading,
        ExcelExportPhase.building,
        ExcelExportPhase.saving,
      });
      expect(progress.first.done, 0);
      expect(progress.first.total, 4);
      expect(progress.first.fraction, 0);
      final reading = progress
          .where((p) => p.phase == ExcelExportPhase.reading)
          .toList();
      expect(reading.last.done, reading.last.total);
      expect(reading.last.fraction, 1);
      for (var i = 1; i < reading.length; i++) {
        expect(reading[i].done, greaterThanOrEqualTo(reading[i - 1].done));
      }
      final book = Excel.decodeBytes(await file.readAsBytes());
      expect(book.tables['교통위반']!.maxRows, 2);
    });

    test('취소하면 파일을 남기지 않고 취소 예외로 알린다', () async {
      expect(const ExcelExportCancelled().toString(), '내보내기를 취소했어요.');
      final cancel = ExcelExportCancelToken();
      cancel.cancel();
      expect(cancel.isCancelled, isTrue);
      await expectLater(
        ExcelExportService.exportToDirectory(
          out,
          excludeWithdraw: false,
          cancel: cancel,
        ),
        throwsA(isA<ExcelExportCancelled>()),
      );
      expect(out.listSync(), isEmpty);

      final readingCancel = ExcelExportCancelToken();
      await expectLater(
        ExcelExportService.exportToDirectory(
          out,
          excludeWithdraw: false,
          cancel: readingCancel,
          onProgress: (p) {
            if (p.phase == ExcelExportPhase.reading && p.done > 0) {
              readingCancel.cancel();
            }
          },
        ),
        throwsA(isA<ExcelExportCancelled>()),
      );
      expect(out.listSync(), isEmpty);
    });
  });

  group('DB 내보내기 저장 위치', () {
    late Directory temp;
    late PathProviderPlatform old;

    setUp(() {
      temp = Directory.systemTemp.createTempSync('sr_db_export_');
      old = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _TempPaths(temp.path);
      SharedPreferences.setMockInitialValues({});
      ExportStorageAccess.androidForTest = true;
    });

    tearDown(() {
      PathProviderPlatform.instance = old;
      ExportStorageAccess.androidForTest = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(ExportStorageAccess.channel, null);
      temp.deleteSync(recursive: true);
    });

    test('임시 사본 경로를 만들고 DB가 아니면 거부하며 정리한다', () async {
      final staged = await DbExportLocation.stage('fixture.db');
      expect(staged.path, '${temp.path}/fixture.db');
      expect(await staged.exists(), isFalse);
      await staged.writeAsString('copy');
      await DbExportLocation.releaseStage(staged);
      expect(await staged.exists(), isFalse);
      await expectLater(
        DbExportLocation.stage('fixture.txt'),
        throwsArgumentError,
      );
      expect(temp.listSync(), isEmpty);
    });

    test('저장 요청은 문서 폴더·DB 전용 표시와 함께 보내고 결과를 그대로 돌려준다', () async {
      final staged = File('${temp.path}/fixture.db')
        ..writeAsStringSync('copy');
      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(ExportStorageAccess.channel, (call) async {
            if (call.method == 'getAndroidSdkInt') return 33;
            calls.add(call);
            return {
              'uri': 'content://media/external/file/42',
              'filename': 'fixture.db',
              'location': 'Documents/mysafetyreport/',
              'downloads': false,
            };
          });

      final saved = await DbExportLocation.publish(staged);
      expect(calls.single.method, 'publish');
      expect(calls.single.arguments, {
        'path': staged.path,
        'databaseOnly': true,
        'filename': 'fixture.db',
        'directory': 'Documents/${PublicFileStorage.folder}/',
        'interactive': false,
      });
      expect(saved!.uri, 'content://media/external/file/42');
      expect(saved.location, 'Documents/mysafetyreport/');
      expect(saved.arguments, {
        'uri': 'content://media/external/file/42',
        'filename': 'fixture.db',
        'location': 'Documents/mysafetyreport/',
        'downloads': false,
      });

      await expectLater(
        DbExportLocation.publish(File('${temp.path}/fixture.txt')),
        throwsArgumentError,
      );
      await DbExportLocation.releaseStage(staged);
      expect(temp.listSync(), isEmpty);
    });
  });
}
