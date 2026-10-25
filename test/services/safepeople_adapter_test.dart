import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/safepeople_adapter.dart';
import 'package:safetyreport/services/raw_detail.dart';
import 'package:safetyreport/services/standalone_parser.dart';

dynamic clone(dynamic value) => jsonDecode(jsonEncode(value));
dynamic atPath(dynamic value, String path) {
  for (final part in path.split('.')) {
    value = value is List ? value[int.parse(part)] : value[part];
  }
  return value;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final contract =
      jsonDecode(
            File('contracts/safepeople-read-vectors.json').readAsStringSync(),
          )
          as Map;
  final exports = <Map<String, dynamic>>[];
  late Directory tempDb;
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    tempDb = Directory.systemTemp.createTempSync('sr-native-parity-');
    await databaseFactory.setDatabasesPath(tempDb.path);
    SharedPreferences.setMockInitialValues({});
  });
  tearDownAll(() async {
    await LocalDbService.closeDb();
    tempDb.deleteSync(recursive: true);
  });
  Future<Map<String, dynamic>> persisted(Map<String, dynamic> input) async {
    await LocalDbService.closeDb();
    await deleteDatabase(await LocalDbService.getDbPath());
    final report = parseJsonToReport({}, input);
    final entry = entryValueFromDetail({}, input);
    await LocalDbService.upsertReport(
      report,
      categoryFromDetail(report, entry),
      entry,
      rawContent: normalizeRawPayloadText(rawContentOf(input)),
      ssnpcCd: report.ssnpcCd,
      ssnpcType: report.ssnpcType,
    );
    final db = await LocalDbService.db;
    // Set the collection clock to the same instant; compare every stored column.
    await db.update('reports', {'synced_at': 1792800000000});
    await db.update('report_raw', {'saved_at': 1792800000000});
    return {
      'reports': await db.query('reports'),
      'report_raw': await db.query('report_raw'),
    };
  }

  test(
    'raw protocol limits use fallback instead of truncating source data',
    () {
      for (final entry in {
        'x' * 1048576: 'native_raw_envelope_too_large',
        'bad\u0000value': 'native_raw_invalid',
        String.fromCharCode(0xd800): 'native_raw_invalid',
      }.entries) {
        final data = clone(contract['base']) as Map<String, dynamic>;
        (data['detail'] as Map)['extra_business_data'] = entry.key;
        expect(
          () => normalizeNativeDetail(
            reportId: data['report_id'] as String,
            detail: data['detail'] as Map<String, dynamic>,
            vehicle: data['vehicle'] as Map<String, dynamic>,
          ),
          throwsA(
            isA<NativeCompatibilityException>().having(
              (e) => e.code,
              'code',
              entry.value,
            ),
          ),
        );
      }
    },
  );
  for (final testCase in contract['cases'] as List) {
    test(testCase['name'] as String, () async {
      final data = clone(contract['base']) as Map<String, dynamic>;
      for (final edit in testCase['edits'] as List) {
        final parts = (edit['path'] as String).split('.');
        dynamic current = data;
        for (final part in parts.take(parts.length - 1)) {
          current = current is List ? current[int.parse(part)] : current[part];
        }
        final key = current is List ? int.parse(parts.last) : parts.last;
        if (edit['remove'] == true) {
          current.remove(key);
        } else {
          current[key] = clone(edit['value']);
        }
      }
      final before = jsonEncode(data);
      Map<String, dynamic> run() => normalizeNativeDetail(
        reportId: data['report_id'] as String,
        detail: data['detail'] as Map<String, dynamic>,
        vehicle: data['vehicle'] as Map<String, dynamic>,
        supplement: data['supplement'] as Map<String, dynamic>?,
        previous: data['previous'] as Map<String, dynamic>?,
        searchedCodes:
            (testCase['searched_codes'] as Map?)?.cast<String, String>() ??
            const {},
      );
      if (testCase.containsKey('error')) {
        expect(
          run,
          throwsA(
            isA<NativeCompatibilityException>().having(
              (e) => e.code,
              'code',
              testCase['error'],
            ),
          ),
        );
        exports.add({'error': testCase['error']});
      } else {
        final value = run();
        for (final entry in (testCase['expected'] as Map).entries) {
          expect(
            atPath(value, entry.key as String),
            entry.value,
            reason: entry.key as String,
          );
        }
        final prepared = prepareRawDetail(value);
        final text = utf8.decode(prepared.canonical);
        expect(text, isNot(contains('secret')));
        expect(
          decompressAndVerifyRawDetail(
            compressRawDetail(prepared.canonical),
            prepared.sha256,
          ),
          prepared.canonical,
        );
        final report = parseJsonToReport(
          {},
          value['result'] as Map<String, dynamic>,
        );
        expect(
          report.carNumber,
          (value['result'] as Map)['SPLMNT_CMPTN_DT'] != null
              ? 'SYNTHETIC-UPDATED'
              : 'SYNTHETIC-CAR',
        );
        if ((testCase['name'] as String).startsWith('withdrawn')) {
          expect(report.status, '취하');
        }
        // 2026-10-25 사용자 결정: 답변 없이 진행 중인 보완은 기한 플래그 없이 앱용으로 받고 '보완요청'으로 본다.
        if ((testCase['name'] as String).endsWith('stays on the app API')) {
          expect(report.status, '보완요청', reason: testCase['name'] as String);
        }
        if (testCase.containsKey('portal_result')) {
          final nativeRows = await persisted(
            value['result'] as Map<String, dynamic>,
          );
          for (final flag in ['N', 'Y', null]) {
            final portal =
                clone(testCase['portal_result']) as Map<String, dynamic>;
            portal['SPLMNT_FNSH_YN'] = flag;
            expect(
              await persisted(portal),
              nativeRows,
              reason: '${testCase['name']} deadline=$flag all DB columns',
            );
          }
        }
        exports.add({'canonical': text, 'sha256': prepared.sha256});
      }
      expect(jsonEncode(data), before);
    });
  }
  tearDownAll(() {
    final path = Platform.environment['SR_NATIVE_DART_PARITY'];
    if (path != null) File(path).writeAsStringSync(jsonEncode(exports));
  });
}
