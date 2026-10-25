import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/native_video_tokens.dart';
import 'package:safetyreport/services/safepeople_adapter.dart';

// 합성 파일명·자격만 사용한다. 실제 응답이나 주소를 fixture로 가져오지 않는다.
String token(int i) =>
    base64Url.encode(utf8.encode('synthetic-file-$i ?&=+#/한글'));
Uri file(String name) =>
    Uri.https('m.safetyreport.go.kr', '/fileDown/synthetic/$name');
Map<String, dynamic> detail() => {
  'singoList': <String, dynamic>{
    'cNo': 'SYN1',
    'cFilesArr': ['second.mp4', 'photo.jpg', 'first.mp4'],
    'urlRfilesArr': [
      file('first.mp4').path,
      file('photo.jpg').path,
      file('second.mp4').path,
    ],
    'tokens': '${token(0)}||${token(2)}',
  },
  'answerList': [
    {
      'cManageFileArr': ['', file('manage.mp4').toString()],
      'cManageFileTokens': '|${token(3)}',
      'cResultFileArr': [file('result.mov').path],
      'cResultFileTokens': token(4),
      'cResultFile2Arr': [file('result2.wmv').path],
      'cResultFile2Tokens': token(5),
    },
    {
      'cManageFileArr': [file('answer2.mp4').path],
      'cManageFileTokens': token(6),
    },
  ],
  'splmntList': [
    {
      'splmntCFilesArr': ['supplement.mp4', 'photo2.jpg'],
      'splmntUrlRfilesArr': [
        file('photo2.jpg').path,
        file('supplement.mp4').path,
      ],
      'splmntTokens': '|${token(7)}',
    },
  ],
};

void main() {
  test(
    'all five groups and multiple answers use URL index, including empty slots',
    () {
      final input = detail();
      final before = jsonEncode(input);
      final tokens = NativeVideoTokens.fromDetail('SYN1', input);
      for (final entry in {
        'first.mp4': 0,
        'second.mp4': 2,
        'manage.mp4': 3,
        'result.mov': 4,
        'result2.wmv': 5,
        'answer2.mp4': 6,
        'supplement.mp4': 7,
      }.entries) {
        final resolved = tokens.resolve(file(entry.key));
        expect(resolved.queryParameters['token'], token(entry.value));
        expect(resolved.path, file(entry.key).path);
        expect(resolved.authority, file(entry.key).authority);
      }
      expect(tokens.resolve(file('photo.jpg')), file('photo.jpg'));
      expect(
        jsonEncode(input),
        before,
        reason: 'does not mutate the storage input',
      );
      final clean = jsonEncode(sanitizeNative(input));
      for (var i = 0; i < 8; i++) {
        expect(clean.contains(token(i)), isFalse);
        expect(tokens.toString().contains(token(i)), isFalse);
      }
    },
  );

  test('query encoding preserves special characters as one token value', () {
    final input = detail();
    final value = utf8.decode(base64Url.decode(token(0)));
    input['singoList']['tokens'] = '$value||';
    final resolved = NativeVideoTokens.fromDetail(
      'SYN1',
      input,
    ).resolve(file('first.mp4'));
    expect(resolved.queryParameters, {'token': value});
    expect(resolved.fragment, isEmpty);
  });

  test(
    'exact filename precedes substring and never uses the name order as token index',
    () {
      final input = detail();
      input['singoList'] = {
        'cNo': 'SYN1',
        'cFilesArr': ['1.mp4', '21.mp4'],
        'urlRfilesArr': [file('21.mp4').path, file('1.mp4').path],
        'tokens': '${token(1)}|${token(2)}',
      };
      final tokens = NativeVideoTokens.fromDetail('SYN1', input);
      expect(tokens.resolve(file('1.mp4')).queryParameters['token'], token(2));
      expect(tokens.resolve(file('21.mp4')).queryParameters['token'], token(1));
    },
  );

  test(
    'unique contained filename uses the same fallback as stored normalization',
    () {
      final input = detail();
      input['singoList'] = {
        'cNo': 'SYN1',
        'cFilesArr': ['clip.mp4'],
        'urlRfilesArr': [file('prefix_clip.mp4').path],
        'tokens': token(0),
      };
      expect(
        NativeVideoTokens.fromDetail(
          'SYN1',
          input,
        ).resolve(file('prefix_clip.mp4')).queryParameters['token'],
        token(0),
      );
    },
  );

  test('unmatched, ambiguous, reused or missing names never guess a token', () {
    for (final names in <Object?>[
      ['unknown.mp4', 'photo.jpg', 'second.mp4'],
      ['first.mp4', 'first.mp4', 'second.mp4'],
      ['mp4', 'photo.jpg', 'mp4'],
      null,
      ['first.mp4'],
    ]) {
      final input = detail();
      input['singoList']['cFilesArr'] = names;
      final tokens = NativeVideoTokens.fromDetail('SYN1', input);
      expect(tokens.resolve(file('first.mp4')), file('first.mp4'));
      expect(tokens.resolve(file('second.mp4')), file('second.mp4'));
      expect(
        tokens.resolve(file('manage.mp4')).hasQuery,
        isTrue,
        reason: 'an unrelated valid group is still usable',
      );
    }
  });

  test('duplicate URL across groups is ambiguous even with the same token', () {
    final input = detail();
    input['answerList'][0]['cManageFileArr'] = [file('first.mp4').path];
    input['answerList'][0]['cManageFileTokens'] = token(0);
    final tokens = NativeVideoTokens.fromDetail('SYN1', input);
    expect(tokens.resolve(file('first.mp4')), file('first.mp4'));
  });

  test(
    'missing tokens and unknown URLs remain unchanged; foreign origins get no token',
    () {
      final input = detail();
      input['singoList']['tokens'] = '';
      input['answerList'][0]['cManageFileArr'] = [
        'https://other.invalid/fileDown/manage.mp4',
      ];
      final tokens = NativeVideoTokens.fromDetail('SYN1', input);
      for (final uri in [
        file('first.mp4'),
        file('unknown.mp4'),
        Uri.https('other.invalid', '/fileDown/manage.mp4'),
        file('second.mp4').replace(query: 'existing=1'),
      ]) {
        expect(tokens.resolve(uri), uri);
      }
    },
  );

  test(
    'different report response is rejected without exposing response values',
    () {
      expect(
        () => NativeVideoTokens.fromDetail('other', detail()),
        throwsA(isA<NativeCompatibilityException>()),
      );
    },
  );
}
