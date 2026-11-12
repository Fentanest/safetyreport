import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/models/rating_batch_result.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/services/db_optimize.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/raw_detail.dart';
import 'package:safetyreport/services/safepeople_adapter.dart';
import 'package:safetyreport/services/standalone_parser.dart';
import 'package:safetyreport/community/capture/list_refetch.dart';
import 'package:safetyreport/community/capture/raw_ingest.dart';
import 'package:safetyreport/community/capture/report_adapter.dart';
import 'package:safetyreport/community/capture/observation_rules.dart' as rules;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Map<String, dynamic> input({
  String? summary = 'Y',
  String? detailed,
  int state = 0,
  int latest = 2,
}) {
  final contract =
      jsonDecode(
            File('contracts/safepeople-read-vectors.json').readAsStringSync(),
          )
          as Map;
  final data = jsonDecode(jsonEncode(contract['base'])) as Map<String, dynamic>;
  final template = (contract['cases'] as List).cast<Map>().singleWhere(
    (c) => c['name'] == 'active incomplete supplement stays on the app API',
  );
  for (final edit in template['edits'] as List) {
    final parts = (edit['path'] as String).split('.');
    dynamic at = data;
    for (final part in parts.take(parts.length - 1)) {
      at = at is List ? at[int.parse(part)] : at[part];
    }
    if (edit['remove'] == true) {
      at.remove(parts.last);
    } else {
      at[parts.last] = jsonDecode(jsonEncode(edit['value']));
    }
  }
  final report = (data['detail'] as Map)['singoList'] as Map;
  report['cNow'] = '$state';
  report['splmntCmptnYn'] = summary;
  report['splmntDmndNo'] = latest;
  (data['vehicle'] as Map)['C_NOW'] = '$state';
  final supplement = data['supplement'] as Map;
  supplement['SPLMNT_CMPTN_YN'] = detailed;
  supplement['SPLMNT_DMND_NO'] = latest;
  final row = Map<String, dynamic>.from(
    ((data['detail'] as Map)['splmntList'] as List).single as Map,
  );
  (data['detail'] as Map)['splmntList'] = [
    for (var n = latest; n > 0; n--)
      {
        ...row,
        'splmntDmndNo': n,
        'splmntCmptnDt': n < latest || summary == 'Y' ? '202610241210' : null,
      },
  ];
  return data;
}

Map<String, dynamic> normalized(Map<String, dynamic> data) =>
    normalizeNativeDetail(
      reportId: data['report_id'] as String,
      detail: data['detail'] as Map<String, dynamic>,
      vehicle: data['vehicle'] as Map<String, dynamic>,
      supplement: data['supplement'] as Map<String, dynamic>?,
      previous: data['previous'] as Map<String, dynamic>?,
    );
Report parse(Map<String, dynamic> envelope) => parseJsonToReport(
  {},
  envelope['result'] as Map<String, dynamic>,
  nativeSupplementCompletion: nativeSupplementCompletionFromEnvelope(envelope),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final flag in ['Y', 'N', null]) {
    test(
      'official app summary $flag directly controls status and pending summary',
      () {
        final e = normalized(input(summary: flag));
        final p = parse(e);
        expect(nativeSupplementCompletionFromEnvelope(e), flag);
        expect(p.status, flag == 'Y' ? '처리중' : '보완요청');
        expect(p.supplementOpen, flag != 'Y');
        expect(p.supplementCount, 2);
        expect(
          (e['result'] as Map)['SPLMNT_CMPTN_YN'],
          isNull,
          reason: 'raw result is not replaced or filled',
        );
      },
    );
  }
  test(
    'matching explicit detail values pass and conflicting values keep the existing rejection',
    () {
      for (final flag in ['Y', 'N']) {
        final e = normalized(input(summary: flag, detailed: flag));
        expect(nativeSupplementCompletionFromEnvelope(e), flag);
        expect(parse(e).status, flag == 'Y' ? '처리중' : '보완요청');
      }
      expect(
        () => normalized(input(summary: 'Y', detailed: 'N')),
        throwsA(
          isA<NativeCompatibilityException>().having(
            (e) => e.code,
            'code',
            'native_snapshot_changed',
          ),
        ),
      );
      final stored = normalized(input());
      ((stored['native'] as Map)['supplement'] as Map)['SPLMNT_CMPTN_YN'] = 'N';
      expect(
        () => nativeSupplementCompletionFromEnvelope(stored),
        throwsA(
          isA<NativeCompatibilityException>().having(
            (e) => e.code,
            'code',
            'native_snapshot_changed',
          ),
        ),
      );
    },
  );
  test(
    'round mismatches are rejected rather than replaced with another completion value',
    () {
      for (final location in ['summary', 'supplement', 'history', 'result']) {
        final e = normalized(input());
        final native = e['native'] as Map;
        switch (location) {
          case 'summary':
            ((native['detail'] as Map)['singoList'] as Map)['splmntDmndNo'] = 1;
          case 'supplement':
            (native['supplement'] as Map)['SPLMNT_DMND_NO'] = 1;
          case 'history':
            (((native['detail'] as Map)['splmntList'] as List).first
                    as Map)['splmntDmndNo'] =
                3;
          case 'result':
            (e['result'] as Map)['SPLMNT_DMND_NO'] = 1;
        }
        expect(
          () => nativeSupplementCompletionFromEnvelope(e),
          throwsA(
            isA<NativeCompatibilityException>().having(
              (e) => e.code,
              'code',
              'native_snapshot_changed',
            ),
          ),
          reason: location,
        );
      }
      final changed = input();
      ((changed['detail'] as Map)['singoList'] as Map)['splmntDmndNo'] = 1;
      expect(
        () => normalized(changed),
        throwsA(
          isA<NativeCompatibilityException>().having(
            (e) => e.code,
            'code',
            'native_snapshot_changed',
          ),
        ),
      );
    },
  );
  test(
    'existing optional summary round rule is kept; missing completion remains unknown',
    () {
      final data = input();
      ((data['detail'] as Map)['singoList'] as Map).remove('splmntDmndNo');
      final e = normalized(data);
      expect(
        nativeSupplementCompletionFromEnvelope(e),
        'Y',
        reason:
            'existing normalizer accepts absent summary number, while detail/history still agree',
      );
      final missing = input(summary: null);
      ((missing['detail'] as Map)['singoList'] as Map).remove('splmntCmptnYn');
      final unknown = normalized(missing);
      expect(nativeSupplementCompletionFromEnvelope(unknown), isNull);
      expect(parse(unknown).status, '보완요청');
      expect(parse(unknown).supplementOpen, isTrue);
    },
  );
  for (final detailFlag in ['Y', 'N', null]) {
    test(
      'summary absent uses explicit detail $detailFlag and preserves the old native rule',
      () {
        final e = normalized(input(summary: detailFlag, detailed: detailFlag));
        (((e['native'] as Map)['detail'] as Map)['singoList'] as Map).remove(
          'splmntCmptnYn',
        );
        expect(nativeSupplementCompletionFromEnvelope(e), isNull);
        final p = parse(e);
        expect(p.status, detailFlag == 'Y' ? '처리중' : '보완요청');
        expect(p.supplementOpen, detailFlag != 'Y');
        expect((e['result'] as Map)['SPLMNT_CMPTN_YN'], detailFlag);
      },
    );
  }
  test(
    'old native raw missing the entire native summary still uses its explicit detail value',
    () {
      for (final shape in ['native', 'summary']) {
        final e = normalized(input(summary: 'Y', detailed: 'Y'));
        if (shape == 'native') {
          e.remove('native');
        } else {
          ((e['native'] as Map)['detail'] as Map).remove('singoList');
        }
        expect(nativeSupplementCompletionFromEnvelope(e), isNull);
        expect(parse(e).status, '처리중');
        expect(parse(e).supplementOpen, isFalse);
        expect((e['result'] as Map)['SPLMNT_CMPTN_YN'], 'Y');
      }
    },
  );
  test(
    'parser rejects two explicit conflicting flags even without a fetch wrapper',
    () {
      final e = normalized(input(summary: 'N', detailed: 'N'));
      expect(
        () => parseJsonToReport(
          {},
          e['result'] as Map<String, dynamic>,
          nativeSupplementCompletion: 'Y',
        ),
        throwsA(
          isA<NativeCompatibilityException>().having(
            (e) => e.code,
            'code',
            'native_snapshot_changed',
          ),
        ),
      );
    },
  );
  test('unrecognized summary flags fail explicitly', () {
    final e = normalized(input());
    (((e['native'] as Map)['detail'] as Map)['singoList']
            as Map)['splmntCmptnYn'] =
        'unknown';
    expect(
      () => nativeSupplementCompletionFromEnvelope(e),
      throwsA(
        isA<NativeCompatibilityException>().having(
          (e) => e.code,
          'code',
          'native_supplement_status_unverified',
        ),
      ),
    );
  });
  test(
    'a new second request remains pending even though the first round was completed',
    () {
      final e = normalized(input(summary: 'N', latest: 2));
      final p = parse(e);
      expect(p.status, '보완요청');
      expect(p.supplementOpen, isTrue);
      expect(p.supplementCount, 2);
      expect(p.supplementCompletedAt, isEmpty);
    },
  );
  for (final state in [10, 20, 30]) {
    test('closed report $state stays closed regardless of fallback', () {
      final e = normalized(input(summary: 'N', state: state));
      final original = parseJsonToReport(
        {},
        e['result'] as Map<String, dynamic>,
      );
      final p = parse(e);
      expect(p.status, original.status);
      expect(p.processingFinish, 'Y');
      expect(p.supplementOpen, isFalse);
    });
  }
  test(
    'native completion display uses submitted time; portal/PC rules and display stay unchanged',
    () {
      final e = normalized(input());
      expect(parse(e).supplementCompletedAt, '2026-10-24 12:10:00');
      for (final flag in ['Y', 'N', null]) {
        final portal = Map<String, dynamic>.from(e['result'] as Map)
          ..remove('STTEMNT_IMAGE_URL_ORG');
        portal['SPLMNT_CMPTN_YN'] = flag;
        portal['SPLMNT_FNSH_YN'] = 'N';
        portal['SPLMNT_FNSH_DT'] = DateTime(
          2026,
          10,
          25,
          15,
          30,
        ).millisecondsSinceEpoch;
        final rawBefore = jsonEncode(portal);
        expect(
          nativeSupplementCompletionFromEnvelope({'result': portal}),
          isNull,
        );
        final before = parseJsonToReport({}, portal),
            after = parseJsonToReport(
              {},
              portal,
              nativeSupplementCompletion: 'Y',
            );
        expect(jsonEncode(portal), rawBefore);
        expect(reportToMap(after), reportToMap(before));
        expect(after.status, flag == 'N' ? '보완요청' : '처리중');
        expect(after.supplementOpen, flag == 'N');
        expect(after.supplementCompletedAt, '2026-10-25 15:30:00');
      }
    },
  );
  test(
    'raw bytes and hash remain exactly identical across parsing and stored reparse',
    () {
      final e = normalized(input());
      final before = jsonEncode(e);
      final raw = prepareRawDetail(e);
      final r = parse(e);
      final reparsed = DbOptimize.parseStoredResult(
        r.id,
        e['result'] as Map<String, dynamic>,
        envelope: e,
      )!;
      expect(reparsed.status, '처리중');
      expect(reparsed.supplementOpen, isFalse);
      expect(jsonEncode(e), before);
      final after = prepareRawDetail(e);
      expect(after.canonical, raw.canonical);
      expect(after.sha256, raw.sha256);
      expect((e['result'] as Map)['SPLMNT_CMPTN_YN'], isNull);
      final oldReport = parseJsonToReport(
        {},
        e['result'] as Map<String, dynamic>,
      );
      final oldInput = buildReportAdapterInput(oldReport, '');
      final freshInput = buildReportAdapterInput(r, '');
      expect(rules.payloadEligible(rules.buildPayload(oldInput)), isFalse);
      expect(rules.payloadEligible(rules.buildPayload(freshInput)), isFalse);
      final oldFields = (oldInput['_raw_fields'] as Map)
          .cast<String, Object?>();
      final freshFields = (freshInput['_raw_fields'] as Map)
          .cast<String, Object?>();
      expect(freshFields, oldFields);
      final body = utf8.decode(raw.canonical);
      expect(
        rawSnapshot(body, '2026-11-12T00:00:00Z', 'fixture', freshFields),
        rawSnapshot(body, '2026-11-12T00:00:00Z', 'fixture', oldFields),
        reason:
            'raw body, raw SHA, supplement and supplement SHA stay identical',
      );
    },
  );
  test(
    'a saved pending report is selected again and corrected on its next detail save',
    () async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      final dir = Directory.systemTemp.createTempSync('supplement-status-');
      await databaseFactory.setDatabasesPath(dir.path);
      SharedPreferences.setMockInitialValues({});
      try {
        final e = normalized(input());
        final r = e['result'] as Map<String, dynamic>;
        final old = parseJsonToReport({}, r);
        expect(old.status, '보완요청');
        await LocalDbService.upsertReport(old, 'traffic', '');
        final db = await LocalDbService.db;
        final saved = (await db.query('reports')).single;
        expect(
          shouldRefetchListItem(
            inPersonalDetail: true,
            listLabel: '진행',
            detailStatusLabel: '진행',
            closed: saved['종결여부'] as String?,
            supplementOpen: saved['보완_미응답'] as String?,
            rebuildFailedPermanent: false,
            failedListLabel: null,
            inCaptureRetry: false,
          ),
          isTrue,
        );
        final fresh = parse(e);
        final update = await LocalDbService.upsertReport(fresh, 'traffic', '');
        expect(update.changed, isTrue);
        final corrected = (await db.query('reports')).single;
        expect(corrected['처리상태'], '처리중');
        expect(corrected['보완_미응답'], 'N');
        expect((e['result'] as Map)['SPLMNT_CMPTN_YN'], isNull);
      } finally {
        await LocalDbService.closeDb();
        dir.deleteSync(recursive: true);
      }
    },
  );
}
