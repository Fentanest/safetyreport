import 'safepeople_adapter.dart';

/// 상세 시트에서만 소유한다. 직렬화·진단 출력·저장용 envelope에 넣지 않는다.
class NativeVideoTokens {
  NativeVideoTokens._(this._tokens);
  final Map<Uri, String> _tokens;

  static bool isVideo(Uri uri) => const {
    'avi',
    'mp4',
    'wav',
    'wmv',
    'mov',
    'exe',
    'webm',
    'mkv',
  }.contains(uri.path.split('.').last.toLowerCase());

  static Uri? _fileUri(Object? value) {
    if (value is! String ||
        value.isEmpty ||
        RegExp(r'[\x00-\x20\\]').hasMatch(value) ||
        value.startsWith('//')) {
      return null;
    }
    final uri = Uri.tryParse(
      value.startsWith('https://')
          ? value
          : 'https://m.safetyreport.go.kr/${value.replaceFirst(RegExp(r'^/+'), '')}',
    );
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host != 'm.safetyreport.go.kr' ||
        uri.port != 443 ||
        uri.userInfo.isNotEmpty ||
        !uri.path.startsWith('/fileDown/') ||
        uri.hasQuery ||
        uri.hasFragment) {
      return null;
    }
    return uri;
  }

  factory NativeVideoTokens.fromDetail(String id, Map<String, dynamic> detail) {
    final report = detail['singoList'];
    if (report is! Map || '${report['cNo']}' != id) {
      throw const NativeCompatibilityException('native_report_mismatch');
    }
    final tokens = <Uri, String>{};
    final seen = <Uri>{};
    void group(Map row, String urlsKey, String tokensKey, [String? namesKey]) {
      final urls = row[urlsKey];
      if (urls is! List) return;
      List<int> indices = List.generate(urls.length, (i) => i);
      var valid = true;
      if (namesKey != null) {
        final names = row[namesKey];
        try {
          if (names is! List) {
            valid = false;
          } else {
            indices = nativeAttachmentIndices(names, urls);
          }
        } on NativeCompatibilityException {
          valid = false;
        }
      }
      final raw = row[tokensKey];
      // 빈 슬롯을 버리면 이후 파일의 토큰 인덱스가 바뀐다.
      final values = raw is String ? raw.split('|') : const <String>[];
      for (final i in indices) {
        final uri = _fileUri(urls[i]);
        if (uri == null || !isVideo(uri)) continue;
        // 같은 주소가 여러 묶음/행에 나오면 출처를 확정할 수 없다.
        if (!seen.add(uri)) {
          tokens.remove(uri);
          continue;
        }
        if (valid && i < values.length && values[i].isNotEmpty) {
          tokens[uri] = values[i];
        }
      }
    }

    group(report, 'urlRfilesArr', 'tokens', 'cFilesArr');
    final answers = detail['answerList'];
    if (answers is List) {
      for (final row in answers.whereType<Map>()) {
        group(row, 'cManageFileArr', 'cManageFileTokens');
        group(row, 'cResultFileArr', 'cResultFileTokens');
        group(row, 'cResultFile2Arr', 'cResultFile2Tokens');
      }
    }
    final supplements = detail['splmntList'];
    if (supplements is List) {
      for (final row in supplements.whereType<Map>()) {
        group(row, 'splmntUrlRfilesArr', 'splmntTokens', 'splmntCFilesArr');
      }
    }
    return NativeVideoTokens._(tokens);
  }

  /// 저장된 주소 전체가 일치할 때만 붙인다. 파일명만으로 다른 주소를 찾지 않는다.
  Uri resolve(Uri uri) {
    final token = _tokens[uri];
    return token == null ? uri : uri.replace(queryParameters: {'token': token});
  }
}
