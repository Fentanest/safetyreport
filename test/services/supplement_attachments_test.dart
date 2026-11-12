import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/capture/report_adapter.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/models/duplicate_group.dart';
import 'package:safetyreport/models/rating_batch_result.dart';
import 'package:safetyreport/services/db_optimize.dart';
import 'package:safetyreport/services/native_video_tokens.dart';
import 'package:safetyreport/services/raw_detail.dart';
import 'package:safetyreport/services/safepeople_adapter.dart';
import 'package:safetyreport/services/standalone_parser.dart';

String url(String file) =>
    'https://m.safetyreport.go.kr/fileDown/synthetic/$file';
Map<String, dynamic> envelope() => {
  'source_api': safepeopleSourceApi,
  'result': <String, dynamic>{
    'C_NO': 'synthetic',
    'C_NOW': 0,
    'STTEMNT_IMAGE_URL_ORG': '',
    'SPLMNT_DMND_NO': 3,
    'SPLMNT_CMPTN_YN': 'N',
    'SPLMNT_CMPTN_DT': 1794400000000,
    'SPLMNT_VHRNO': 'should-not-replace',
    'SPLMNT_RN_ADRES': 'should-not-replace',
    'VHRNO': 'original',
    'RN_ADRES': 'original',
    'ARR_C_FILES': [
      {'FILE_URL': url('original.jpg'), 'ORGINL_FILE_NM': 'original.jpg'},
    ],
  },
  'native': {
    'detail': {
      'singoList': {
        'cNo': 'synthetic',
        'cFilesArr': ['original.jpg'],
        'urlRfilesArr': [url('original.jpg')],
      },
      'splmntList': [
        {
          'splmntDmndNo': 3,
          'splmntCFilesArr': ['later.png'],
          'splmntUrlRfilesArr': [url('later.png')],
        },
        {
          'splmntDmndNo': 1,
          'splmntCmptnYn': 'N',
          'splmntCFilesArr': ['original.jpg', 'first.jpg', 'movie.mp4'],
          'splmntUrlRfilesArr': [
            url('movie.mp4'),
            url('original.jpg'),
            url('first.jpg'),
          ],
          'splmntTokens': 'video-secret|image-secret|image-secret',
        },
        {
          'splmntDmndNo': 2,
          'splmntCFilesArr': ['first.jpg', 'document.pdf'],
          'splmntUrlRfilesArr': [url('document.pdf'), url('first.jpg')],
        },
      ],
    },
  },
};
Report parse(Map<String, dynamic> e) => parseJsonToReport(
  {},
  e['result'] as Map<String, dynamic>,
  supplementFiles: supplementAttachmentFiles(e),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'all rounds, unordered name/address pairs, original and repeat dedup; incomplete files visible',
    () {
      final e = envelope();
      final r = parse(e);
      expect(r.attachedPhotos, url('original.jpg'));
      expect(r.attachedFiles, '');
      expect(r.supplementPhotos, '${url('first.jpg')}\n${url('later.png')}');
      expect(r.supplementFiles, '${url('movie.mp4')}\n${url('document.pdf')}');
      expect(r.carNumber, 'original');
      expect(r.location, 'original');
      expect(r.status, '보완요청');
      final copied = Report.fromJson(reportToMap(r.copyWith(name: 'copy')));
      expect(copied.supplementPhotos, r.supplementPhotos);
      expect(copied.supplementFiles, r.supplementFiles);
      final member = DuplicateMember.fromJson({
        ...reportToMap(r),
        'group_id': 'synthetic-group',
        'report_id': r.id,
      });
      final memberRoundtrip = DuplicateMember.fromJson(member.toJson());
      expect(memberRoundtrip.report.supplementPhotos, r.supplementPhotos);
      expect(memberRoundtrip.report.supplementFiles, r.supplementFiles);
      final reparsed = DbOptimize.parseStoredResult(
        'synthetic',
        e['result'] as Map<String, dynamic>,
        envelope: e,
      )!;
      expect(reparsed.supplementFiles, r.supplementFiles);
    },
  );
  test('raw envelope, raw hash and community adapter input are unchanged', () {
    final e = sanitizeNative(envelope()) as Map<String, dynamic>;
    final before = jsonEncode(e);
    final rawBefore = prepareRawDetail(e);
    final plain = parseJsonToReport({}, e['result'] as Map<String, dynamic>);
    final supplemented = parse(e);
    expect(jsonEncode(e), before);
    final rawAfter = prepareRawDetail(e);
    expect(rawAfter.sha256, rawBefore.sha256);
    expect(rawAfter.canonical, rawBefore.canonical);
    expect(
      buildReportAdapterInput(supplemented, ''),
      buildReportAdapterInput(plain, ''),
    );
    expect(before, isNot(contains('video-secret')));
  });
  test(
    'null completion is accepted; video uses the supplement token paired to the address',
    () {
      final e = envelope();
      (e['result'] as Map)['SPLMNT_CMPTN_YN'] = null;
      expect(parse(e).supplementFiles, contains(url('movie.mp4')));
      final tokens = NativeVideoTokens.fromDetail(
        'synthetic',
        (e['native'] as Map)['detail'] as Map<String, dynamic>,
      );
      expect(
        tokens.resolve(Uri.parse(url('movie.mp4'))).queryParameters['token'],
        'video-secret',
      );
    },
  );
  test('portal/PC input and expired server attachments remain empty', () {
    final e = envelope();
    expect(supplementAttachmentFiles({'result': e['result']}), isEmpty);
    final r = parseJsonToReport({}, e['result'] as Map<String, dynamic>);
    expect(r.supplementPhotos, '');
    expect(r.supplementFiles, '');
    for (final row
        in ((e['native'] as Map)['detail'] as Map)['splmntList'] as List) {
      (row as Map)['splmntUrlRfilesArr'] = [];
    }
    expect(parse(e).supplementPhotos, '');
    expect(parse(e).supplementFiles, '');
  });
  test('ambiguous pair or foreign report fails explicitly', () {
    final e = envelope();
    final h =
        (((e['native'] as Map)['detail'] as Map)['splmntList'] as List).first
            as Map;
    h['splmntCFilesArr'] = ['unmatched.jpg'];
    expect(() => parse(e), throwsA(isA<NativeCompatibilityException>()));
    ((e['native'] as Map)['detail'] as Map)['singoList'] = {'cNo': 'other'};
    expect(() => parse(e), throwsA(isA<NativeCompatibilityException>()));
  });
}
