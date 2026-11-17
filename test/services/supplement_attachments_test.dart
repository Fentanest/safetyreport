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
  // 공식 앱용 응답의 "첨부 없는 보완 회차" 모양(2026-11-17 S20 실측): 이름 배열 키가 없고,
  // 이름 문자열 3개가 null, 주소는 빈 배열. 값은 합성이고 모양만 같다.
  Map<String, dynamic> noAttachmentRound(int number) => {
    'splmntDmndNo': number,
    'splmntUrlRfilesArr': <String>[],
    'splmntCFiles': null,
    'splmntCFilesView': null,
    'splmntCRFiles': null,
  };
  List splmnt(Map<String, dynamic> e) =>
      ((e['native'] as Map)['detail'] as Map)['splmntList'] as List;
  void setRounds(Map<String, dynamic> e, List<Object?> rounds) =>
      ((e['native'] as Map)['detail'] as Map)['splmntList'] = <Object?>[
        ...rounds,
      ];

  test('a supplement round with no attachments at all is read as no files', () {
    final only = envelope();
    setRounds(only, [noAttachmentRound(1)]);
    expect(supplementAttachmentFiles(only), isEmpty);
    final r = parse(only);
    expect(r.supplementPhotos, '');
    expect(r.supplementFiles, '');
    final reparsed = DbOptimize.parseStoredResult(
      'synthetic',
      only['result'] as Map<String, dynamic>,
      envelope: only,
    );
    expect(reparsed, isNotNull);
    expect(reparsed!.supplementFiles, '');

    // Other rounds of the same report keep their files exactly as before.
    final mixed = envelope();
    final expected = parse(envelope());
    setRounds(mixed, [...splmnt(mixed), noAttachmentRound(4)]);
    final m = parse(mixed);
    expect(m.supplementPhotos, expected.supplementPhotos);
    expect(m.supplementFiles, expected.supplementFiles);
  });

  test('missing name array is still rejected whenever a name or address exists', () {
    for (final key in ['splmntCFiles', 'splmntCFilesView', 'splmntCRFiles']) {
      final e = envelope();
      setRounds(e, [noAttachmentRound(1)..[key] = 'synthetic-name.jpg']);
      expect(
        () => parse(e),
        throwsA(isA<NativeCompatibilityException>()),
        reason: 'name only in $key',
      );
    }
    final withAddress = envelope();
    setRounds(withAddress, [
      noAttachmentRound(1)..['splmntUrlRfilesArr'] = [url('x.jpg')],
    ]);
    expect(
      () => parse(withAddress),
      throwsA(isA<NativeCompatibilityException>()),
    );
  });

  test('count mismatch and non-list values stay rejected', () {
    final counts = envelope();
    (splmnt(counts).first as Map)['splmntCFilesArr'] = ['later.png', 'b.jpg'];
    expect(() => parse(counts), throwsA(isA<NativeCompatibilityException>()));
    final textNames = envelope();
    (splmnt(textNames).first as Map)['splmntCFilesArr'] = 'later.png';
    expect(
      () => parse(textNames),
      throwsA(isA<NativeCompatibilityException>()),
    );
    final textUrls = envelope();
    (splmnt(textUrls).first as Map)['splmntUrlRfilesArr'] = url('later.png');
    expect(
      () => parse(textUrls),
      throwsA(isA<NativeCompatibilityException>()),
    );
    final emptyNamesKept = envelope();
    setRounds(emptyNamesKept, [
      noAttachmentRound(1)..['splmntUrlRfilesArr'] = 'not-a-list',
    ]);
    expect(
      () => parse(emptyNamesKept),
      throwsA(isA<NativeCompatibilityException>()),
    );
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
