// 아이폰의 공식 연결 실패(전송 오류·지원 대기)를 삼키는 처리 지점의 재고 검사.
//
// 범위(매 실행 때 import 로 다시 계산한다): `lib/` 안에서 아래 [_roots] 중 하나를 직접 import 하는 파일.
// 지점의 종류: (1) 넓은 catch — 형식 없음·Object·Exception·UserFacingError, (2) catchError/onError 콜백,
// (3) Timer 의 async 콜백(반환 Future 를 받는 곳이 없다).
// 규칙: 그 지점이 try 안에서 공식 연결을 부르면 아래 둘 중 하나여야 한다.
//   - 처리가 오류의 종류·안내를 보존한다(isOfficialIosFailure/officialFailureMessage/userMessage/
//     UserFacingError/userErrorMessage/describeLoginFailure 를 쓰거나 rethrow 한다), 또는
//   - [_manifest]에 지점별로 이유·owner·그것을 검증하는 시험 이름과 함께 올라 있다.
// 새 지점·본문이 바뀐 지점·사라진 지점은 목록과 달라져 실패한다. 파일 전체 예외는 두지 않는다.
// 한계: 구문만 본다(형식 해석·호출 그래프 없음). 공식 연결을 부르는지는 [_officialCall] 식별자로 판단하므로,
// 새 공식 연결 진입점이 생기면 이 식별자 목록도 함께 넓혀야 한다.
// ignore_for_file: depend_on_referenced_packages
import 'dart:convert';
import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

const _roots = [
  'official_ios_transport.dart',
  'official_ios_failure.dart',
  'safepeople_client_identity.dart',
  'standalone_api_service.dart',
  'standalone_auth_service.dart',
  'safepeople_api_service.dart',
  'photo_capture_time.dart',
  'attachment_cache.dart',
];

final _officialCall = RegExp(
  r'StandaloneApiService\.|SafepeopleApiService\.|'
  r'StandaloneAuthService\.(login|relogin|ensureValid|refresh|readNative|nativeCred|saveNative)|'
  r'OfficialIos|fetchCaptureTime|collectPhotoCapture|AttachmentCache\.|IosVideoDownload|'
  r'SunwiService\.|fetchAttachment|openAttachment|fetchOfficial|\bclient\.(send|get|post)|'
  r'\.fetchDetail|\.fetchTotalCount|_getWithRetry|_postJson|_read\(|_post\(|_session\(|'
  r'fetchStandalone|refreshSessionIfNeeded|relogin\(',
);
final _preserves = RegExp(
  r'isOfficialIosFailure|officialFailureMessage|userErrorMessage|UserFacingError|'
  r'userMessage|describeLoginFailure|\brethrow\b',
);

class Site {
  Site(this.file, this.decl, this.ordinal, this.kind, this.hash, this.line);
  final String file, decl, kind, hash;
  final int ordinal, line;
  String get id => '$file#$decl#$kind#$ordinal#$hash';
}

class _Collector extends RecursiveAstVisitor<void> {
  _Collector(this.file, this.lines);
  final String file;
  final dynamic lines;
  final sites = <Site>[];
  final _counts = <String, int>{};

  String _decl(AstNode n) {
    for (AstNode? p = n.parent; p != null; p = p.parent) {
      if (p is MethodDeclaration) return p.name.lexeme;
      if (p is FunctionDeclaration) return p.name.lexeme;
      if (p is ConstructorDeclaration) return p.name?.lexeme ?? '<new>';
    }
    return '<top>';
  }

  String _hash(String source) => sha256
      .convert(utf8.encode(source.replaceAll(RegExp(r'\s+'), ' ')))
      .toString()
      .substring(0, 12);

  void _add(AstNode n, String kind, String hashed) {
    final decl = _decl(n);
    final ordinal = _counts.update(
      '$decl#$kind',
      (v) => v + 1,
      ifAbsent: () => 0,
    );
    sites.add(
      Site(file, decl, ordinal, kind, _hash(hashed), lines.getLocation(n.offset).lineNumber),
    );
  }

  @override
  void visitCatchClause(CatchClause n) {
    final type = n.exceptionType?.toString();
    final generic =
        type == null || {'Object', 'Exception', 'UserFacingError'}.contains(type);
    final tryBody = n.parent is TryStatement
        ? (n.parent as TryStatement).body.toSource()
        : '';
    if (generic &&
        _officialCall.hasMatch(tryBody) &&
        !_preserves.hasMatch(n.body.toSource())) {
      _add(n, 'catch', n.toSource());
    }
    super.visitCatchClause(n);
  }

  @override
  void visitMethodInvocation(MethodInvocation n) {
    if (n.methodName.name == 'catchError') {
      final text = n.toSource();
      final target = n.target?.toSource() ?? '';
      if (_officialCall.hasMatch(target) && !_preserves.hasMatch(text)) {
        _add(n, 'catchError', text);
      }
    }
    if (n.methodName.name == 'periodic' || n.methodName.name == 'Timer') {
      for (final a in n.argumentList.arguments) {
        if (a is FunctionExpression && a.body.isAsynchronous) {
          final text = a.toSource();
          if (_officialCall.hasMatch(text) && !_preserves.hasMatch(text)) {
            _add(n, 'timer-async', text);
          }
        }
      }
    }
    super.visitMethodInvocation(n);
  }
}

List<Site> scan() {
  final out = <Site>[];
  final files =
      Directory('lib')
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.dart'))
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));
  for (final f in files) {
    final src = f.readAsStringSync();
    if (!_roots.any((r) => src.contains("/$r'") || src.contains("'$r'"))) continue;
    final parsed = parseString(content: src, throwIfDiagnostics: false);
    final c = _Collector(f.path, parsed.lineInfo);
    parsed.unit.accept(c);
    out.addAll(c.sites);
  }
  return out;
}

/// 의도된 무시/별도 소유 — 지점별 이유·owner·검증 시험. id 는 file#선언#종류#순번#본문해시.
const _manifest = <Map<String, String>>[
  {
    'id': 'lib/services/standalone_api_service.dart#fetchReportDetail#catch#0#c8a11817cb86',
    'reason':
        '포털 보강 응답에서 기관 코드를 배우는 로컬 처리(SharedPreferences)뿐이다. 공식 연결을 부르지 않으므로 T/P가 올 수 없고, 실패해도 상세 결과에 영향이 없다.',
    'owner': 'StandaloneApiService.fetchReportDetail',
    'test': 'learnAgencyCodesFromPortal({',
  },
  {
    'id': 'lib/widgets/report_detail_sheet.dart#_prepareHeaders#catch#0#db645f23c5f4',
    'reason':
        '오류를 _setFailure 한 곳으로 넘긴다. 아이폰의 정해진 안내(_supportWait)를 두고 멈추며 자동 재시도하지 않는다(인증 재조회 경로 _onError 도 같은 함수).',
    'owner': '_RetryableImageState._setFailure',
    'test': 'iPhone: bare official host photo starts no native request and no NetworkImage',
  },
];

void main() {
  test('every official-connection handling site is verified or explicitly owned', () {
    final found = {for (final s in scan()) s.id: s};
    final listed = {for (final m in _manifest) m['id']!: m};
    final unlisted = found.keys.where((k) => !listed.containsKey(k)).toList()..sort();
    final stale = listed.keys.where((k) => !found.containsKey(k)).toList()..sort();
    expect(
      unlisted,
      isEmpty,
      reason:
          '새 지점이거나 본문이 바뀌었어요. 오류의 종류·안내를 보존하게 고치거나(rethrow·'
          'isOfficialIosFailure 등), 이유·owner·시험과 함께 목록에 올리세요:\n'
          '${unlisted.map((k) => '${found[k]!.file}:${found[k]!.line}  $k').join('\n')}',
    );
    expect(stale, isEmpty, reason: '목록에만 있는 지점(사라졌거나 본문이 바뀜): $stale');
  });

  test('every manifest entry names a reason, an owner and an existing test', () {
    final tests = Directory('test')
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) => f.path.endsWith('.dart'))
        .map((f) => f.readAsStringSync())
        .join('\n');
    for (final m in _manifest) {
      expect(m['reason'], isNotEmpty, reason: m['id']);
      expect(m['owner'], isNotEmpty, reason: m['id']);
      final test = m['test'] ?? '';
      expect(test, isNotEmpty, reason: m['id']);
      expect(tests, contains(test), reason: 'no such test text for ${m['id']}: $test');
    }
    // 파일 전체 예외 금지: 같은 파일의 항목이 지점 id 로만 구별된다.
    expect(_manifest.map((m) => m['id']).toSet().length, _manifest.length);
  });
}
