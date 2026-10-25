// 실기기 없이 공식 앱용 API 로 신고를 다시 읽어, 포털로 넘어가는 사유를 확인하는 도구(읽기 전용).
// 환경변수가 없으면 건너뛴다(일반 flutter test 에는 영향 없음).
//   SR_NH_INPUT=<jsonl: {"id": 신고 ID, "previous": 포털 원문 envelope}>  SR_NH_ENV=<.env: ID·PW·PN>
// 출력에는 신고 ID·본문·계정 값을 넣지 않는다: 순번, 사유 코드, 첨부 구조(개수·일치 수)만.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/safepeople_adapter.dart';
import 'package:safetyreport/services/safepeople_api_service.dart';
import 'package:safetyreport/services/safepeople_client_identity.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Recording extends http.BaseClient {
  _Recording(this._inner, this.onDetail, [this.onSupplement]);
  final http.Client _inner;
  final void Function(Map<String, dynamic>) onDetail;
  final void Function(Map<String, dynamic>)? onSupplement;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final response = await _inner.send(request);
    final isDetail = request.url.path.endsWith('mySingoDetail');
    final isSupplement = request.url.path.endsWith('selectMySafeReportSplmnt');
    if (!isDetail && !isSupplement) return response;
    final bytes = await response.stream.toBytes();
    try {
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is Map<String, dynamic>) {
        isDetail ? onDetail(decoded) : onSupplement?.call(decoded);
      }
    } catch (_) {}
    return http.StreamedResponse(
      Stream.value(bytes),
      response.statusCode,
      headers: response.headers,
      request: response.request,
    );
  }
}

Map<String, String> _readEnv(String path) {
  final out = <String, String>{};
  for (final line in File(path).readAsLinesSync()) {
    final i = line.indexOf('=');
    if (i < 0 || line.trimLeft().startsWith('#')) continue;
    var v = line.substring(i + 1).trim();
    if (v.length >= 2 && (v.startsWith('"') || v.startsWith("'"))) {
      v = v.substring(1, v.length - 1);
    }
    out[line.substring(0, i).trim()] = v;
  }
  return out;
}

String _flag(Object? v) {
  if (v == null) return 'null(json)';
  final t = '$v';
  if (t.length <= 3) return '"$t"';
  const known = ['null', 'NULL', 'true', 'false', 'None', 'none', 'undefined'];
  return known.contains(t) ? 'string:"$t"' : 'len${t.length}:${v.runtimeType}';
}

String _supplementShape(
  Map<String, dynamic>? detail,
  Map<String, dynamic>? supplement,
) {
  final body = detail?['body'];
  final report = body is Map ? body['singoList'] : null;
  final history = body is Map ? body['splmntList'] : null;
  final answers = body is Map ? body['answerList'] : null;
  final sBody = supplement?['body'];
  final data = sBody is Map ? sBody['splmntData'] : null;
  return 'cNow=${_flag(report is Map ? report['cNow'] : null)} '
      'report.splmntCmptnYn=${_flag(report is Map ? report['splmntCmptnYn'] : null)} '
      'history=${history is List ? history.length : history.runtimeType} '
      'answers=${answers is List ? answers.length : answers.runtimeType} '
      'splmntData=${data is Map ? 'map' : data.runtimeType} '
      'SPLMNT_CMPTN_YN=${_flag(data is Map ? data['SPLMNT_CMPTN_YN'] : null)} '
      'SPLMNT_CMPTN_DT=${data is Map ? (data['SPLMNT_CMPTN_DT'] == null ? 'null' : 'len${'${data['SPLMNT_CMPTN_DT']}'.length}') : '-'}';
}

String _attachmentShape(Map<String, dynamic>? detail) {
  final body = detail?['body'];
  final report = body is Map ? body['singoList'] : null;
  if (report is! Map) return 'no_report';
  final names = report['cFilesArr'], urls = report['urlRfilesArr'];
  if (names is! List || urls is! List) {
    return 'names=${names.runtimeType} urls=${urls.runtimeType}';
  }
  final counts = [
    for (final n in names)
      urls.where((u) => '$n'.isNotEmpty && '$u'.contains('$n')).length,
  ];
  final tail = [
    for (final n in names)
      urls.where((u) => '$n'.isNotEmpty && '$u'.split('/').last == '$n').length,
  ];
  final dupNames = names.length - names.map((n) => '$n').toSet().length;
  final emptyNames = names.where((n) => '${n ?? ''}'.trim().isEmpty).length;
  return 'names=${names.length} urls=${urls.length} contains_matches=$counts '
      'exact_tail_matches=$tail duplicate_names=$dupNames empty_names=$emptyNames '
      'name_types=${names.map((n) => n.runtimeType).toSet()}';
}

void main() {
  final env = Platform.environment;
  final input = env['SR_NH_INPUT'];
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'native re-read reasons (harness)',
    () async {
      HttpOverrides.global = null; // 실제 공식 서버로 읽는다.
      final cred = _readEnv(env['SR_NH_ENV']!);
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.standaloneUsername: cred['ID']!,
        AppPrefsKeys.appMode: 'standalone',
        AppPrefsKeys.secureStorageV10Migrated: true,
      });
      FlutterSecureStorage.setMockInitialValues({
        AppPrefsKeys.standalonePassword: cred['PW']!,
      });
      SafepeopleClientIdentity.setDeviceForTest('30', 'Redmi K20 Pro');
      SafepeopleApiService.enabledForTest = true;
      Map<String, dynamic>? lastDetail, lastSupplement;
      final inner = IOClient(HttpClient());
      SafepeopleApiService.httpClientFactoryForTest = () => _NoClose(
        _Recording(inner, (d) => lastDetail = d, (d) => lastSupplement = d),
      );

      final lines = File(
        input!,
      ).readAsLinesSync().where((l) => l.trim().isNotEmpty);
      var index = 0;
      for (final line in lines) {
        index++;
        final row = jsonDecode(line) as Map<String, dynamic>;
        final id = '${row['id']}';
        final previous = (row['previous'] as Map).cast<String, dynamic>();
        lastDetail = null;
        lastSupplement = null;
        String outcome;
        try {
          final native = await SafepeopleApiService.fetchDetail(
            id,
            previous: () async => previous,
          );
          if (native == null) {
            outcome = 'disabled';
          } else {
            final a = (native['result'] as Map).cast<String, dynamic>();
            final b =
                (previous['result'] as Map?)?.cast<String, dynamic>() ?? {};
            final common = a.keys.where(b.containsKey).toList()..sort();
            final differ = [
              for (final k in common)
                if (jsonEncode(a[k]) != jsonEncode(b[k])) k,
            ];
            List<String> codes(Object? answers, String key) => [
              if (answers is List)
                for (final x in answers)
                  if (x is Map) '${x[key]}',
            ];
            final codeEqual =
                jsonEncode(codes(a['answers'], 'C_MANAGE_ORG')) ==
                jsonEncode(codes(b['answers'], 'C_MANAGE_ORG'));
            final nameEqual =
                jsonEncode(codes(a['answers'], 'C_MANAGE_ORG_NAME')) ==
                jsonEncode(codes(b['answers'], 'C_MANAGE_ORG_NAME'));
            final codeShape = codes(a['answers'], 'C_MANAGE_ORG')
                .map(
                  (c) => RegExp(r'^\d{7}$').hasMatch(c)
                      ? '7digit'
                      : 'len${c.length}',
                )
                .toList();
            outcome =
                'native_ok | common=${common.length} differ=$differ | '
                'answers=${(a['answers'] as List?)?.length} agency_code_equal=$codeEqual '
                'agency_name_equal=$nameEqual code_shape=$codeShape '
                'sources=${jsonEncode(native['compatibility']?['agency_code_sources'])}';
          }
        } on NativeCompatibilityException catch (e) {
          outcome = e.code;
        } catch (e) {
          outcome = 'error:${e.runtimeType}';
        }
        final shape = outcome == 'native_attachment_mismatch'
            ? ' | ${_attachmentShape(lastDetail)}'
            : outcome == 'native_supplement_status_unverified'
            ? ' | ${_supplementShape(lastDetail, lastSupplement)}'
            : '';
        // ignore: avoid_print
        print('item $index: $outcome$shape');
      }
      inner.close();
    },
    timeout: const Timeout(Duration(minutes: 10)),
    skip: input == null ? 'native harness: SR_NH_INPUT 가 있을 때만 실행' : false,
  );
}

/// 공용 연결을 요청마다 닫지 않게 한다(하네스 안에서만).
class _NoClose extends http.BaseClient {
  _NoClose(this._inner);
  final http.Client _inner;
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      _inner.send(request);
  @override
  void close() {}
}
