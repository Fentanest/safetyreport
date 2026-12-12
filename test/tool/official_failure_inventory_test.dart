// iOS 공식 오류 처리 재고: 수집과 의미 판정을 분리한다.
// Lib 전체 AST의 직접 공식 호출/처리 helper, 2단계 선언 도달,
// 변수 수신 send/get/post/prepare/inventory/enqueue/receipt/closeAndWait/cancelAndWait
// 상위집합에서 모든 catch(명시 타입 포함), finally, catchError, unawaited,
// onError와 async Timer를 수집한다. formatter/rethrow 이름은 제외 근거가 아니다.
// 모든 후보(보존·로컬·다른 owner 포함)를 클래스/선언/종류/순번/전체 try hash로
// JSON 검토 목록에 고정한다. 별개 AST 노드는 같은 본문이어도 합치지 않는다.
// 목록은 자동 갱신하지 않는다. 변경은 종류/최종 owner/실패 주입을 다시 검토해야 한다.
// Resolved 인스턴스 호출 대조는 tool/ios_ident/official_instance_inventory.dart도 사용한다.
// 문법/이름 상위집합은 임의 dynamic/외부 패키지의 완전한 효과 그래프 증명이 아니다.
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

/// (B) 도달 계산의 시작: 공식 연결을 직접 만드는 모듈. 이 파일들이 선언한 공개 함수가 시작 집합이다.
const _reachRoots = [
  'official_ios_transport.dart',
  'safepeople_client_identity.dart',
  'standalone_api_service.dart',
  'standalone_auth_service.dart',
  'safepeople_api_service.dart',
  'photo_capture_time.dart',
  'attachment_cache.dart',
  'sunwi_service.dart',
  'ios_video_download.dart',
];

final _officialCall = RegExp(
  r'isOfficialIosFailure|stopsOfficialIosRun|isOfficialIosItemFailure|officialFailureMessage|awaitOfficialIosCleanup|StandaloneApiService\.|SafepeopleApiService\.|'
  r'StandaloneAuthService\.(login|relogin|ensureValid|refresh|readNative|nativeCred|saveNative)|'
  r'OfficialIos|fetchCaptureTime|collectPhotoCapture|AttachmentCache\.|IosVideoDownload|'
  r'SunwiService\.|fetchAttachment|openAttachment|fetchOfficial|\bclient\.(send|get|post)|'
  r'\.fetchDetail|\.fetchTotalCount|_getWithRetry|_postJson|_read\(|_post\(|_session\(|'
  r'fetchStandalone|refreshSessionIfNeeded|relogin\(',
);

class Site {
  Site(
    this.file,
    this.decl,
    this.ordinal,
    this.kind,
    this.hash,
    this.line,
    this.offset,
  );
  final String file, decl, kind, hash;
  final int ordinal, line, offset;
  String get id => '$file#$decl#$kind#$ordinal#$hash';
}

class _Collector extends RecursiveAstVisitor<void> {
  _Collector(this.file, this.lines);
  final String file;
  final dynamic lines;
  final sites = <Site>[];
  final _counts = <String, int>{};

  String _decl(AstNode n) => _declarationPath(n);

  String _hash(String source) =>
      sha256.convert(utf8.encode(source)).toString().substring(0, 12);

  void _add(AstNode n, String kind, String hashed) {
    final decl = _decl(n);
    final ordinal = _counts.update(
      '$decl#$kind',
      (v) => v + 1,
      ifAbsent: () => 0,
    );
    sites.add(
      Site(
        file,
        decl,
        ordinal,
        kind,
        _hash('${_declarationSource(n)}\n$hashed'),
        lines.getLocation(n.offset).lineNumber,
        n.offset,
      ),
    );
  }

  @override
  void visitTryStatement(TryStatement n) {
    if (n.finallyBlock != null && _officialCall.hasMatch(n.toSource())) {
      _add(n.finallyBlock!, 'finally', n.toSource());
    }
    super.visitTryStatement(n);
  }

  @override
  void visitCatchClause(CatchClause n) {
    final tryBody = n.parent is TryStatement
        ? (n.parent as TryStatement).body.toSource()
        : '';
    if (_officialCall.hasMatch(tryBody) ||
        _officialCall.hasMatch(n.body.toSource()) ||
        file.endsWith('/official_ios_failure.dart')) {
      _add(n, 'catch', n.parent!.toSource());
    }
    super.visitCatchClause(n);
  }

  @override
  void visitMethodInvocation(MethodInvocation n) {
    if (n.methodName.name == 'catchError') {
      final text = n.toSource();
      final target = n.target?.toSource() ?? '';
      if (_officialCall.hasMatch(target) || _officialCall.hasMatch(text)) {
        _add(n, 'catchError', text);
      }
    }
    if (n.methodName.name == 'periodic' || n.methodName.name == 'Timer') {
      for (final a in n.argumentList.arguments) {
        if (a is FunctionExpression && a.body.isAsynchronous) {
          final text = a.toSource();
          if (_officialCall.hasMatch(text)) {
            _add(n, 'timer-async', text);
          }
        }
      }
    }
    super.visitMethodInvocation(n);
  }
}

String _declarationSource(AstNode node) {
  for (AstNode? p = node.parent; p != null; p = p.parent) {
    if (p is MethodDeclaration ||
        p is FunctionDeclaration ||
        p is ConstructorDeclaration) {
      return p.toSource();
    }
  }
  return node.toSource();
}

String _declarationPath(AstNode node) {
  final names = <String>[];
  for (AstNode? p = node.parent; p != null; p = p.parent) {
    if (p is MethodDeclaration) names.insert(0, p.name.lexeme);
    if (p is FunctionDeclaration) names.insert(0, p.name.lexeme);
    if (p is ConstructorDeclaration) names.insert(0, p.name?.lexeme ?? '<new>');
  }
  return [_enclosingClass(node) ?? '<library>', ...names].join('.');
}

String? _enclosingClass(AstNode n) {
  for (AstNode? p = n.parent; p != null; p = p.parent) {
    if (p is ClassDeclaration) return p.namePart.typeName.lexeme;
    if (p is ExtensionDeclaration || p is MixinDeclaration) return null;
  }
  return null;
}

class _Decls extends RecursiveAstVisitor<void> {
  final out = <String, AstNode>{};
  @override
  void visitMethodDeclaration(MethodDeclaration n) {
    out['${_enclosingClass(n) ?? ''}.${n.name.lexeme}'] = n;
    super.visitMethodDeclaration(n);
  }

  @override
  void visitFunctionDeclaration(FunctionDeclaration n) {
    if (n.parent is CompilationUnit) out['.${n.name.lexeme}'] = n;
    super.visitFunctionDeclaration(n);
  }
}

class _Calls extends RecursiveAstVisitor<void> {
  _Calls(this.cls);
  final String? cls;
  final keys = <String>{};
  @override
  void visitMethodInvocation(MethodInvocation n) {
    final t = n.target;
    final name = n.methodName.name;
    if (t is SimpleIdentifier) {
      keys.add('${t.name}.$name');
    } else if (t == null) {
      keys.add('${cls ?? ''}.$name');
      keys.add('.$name');
    }
    super.visitMethodInvocation(n);
  }

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression n) {
    keys.add('${n.constructorName.type.name.lexeme}.new');
    super.visitInstanceCreationExpression(n);
  }
}

/// 시작 집합에서 [rounds] 단계 전이한 도달 키 집합.
Set<String> computeReach(Map<String, CompilationUnit> units, {int rounds = 2}) {
  var reach = <String>{};
  for (final e in units.entries) {
    if (!_reachRoots.any((r) => e.key.endsWith('/$r'))) continue;
    final d = _Decls();
    e.value.accept(d);
    reach.addAll(d.out.keys.where((k) => !k.contains('._')));
  }
  for (var r = 0; r < rounds; r++) {
    final next = <String>{...reach};
    for (final e in units.entries) {
      final d = _Decls();
      e.value.accept(d);
      for (final en in d.out.entries) {
        if (en.key.contains('._')) continue;
        final cls = en.key.split('.').first;
        final c = _Calls(cls.isEmpty ? null : cls);
        en.value.accept(c);
        if (c.keys.any(reach.contains)) next.add(en.key);
      }
    }
    reach = next;
  }
  return reach;
}

class _ReachCollector extends RecursiveAstVisitor<void> {
  _ReachCollector(this.file, this.lines, this.reach);
  final String file;
  final dynamic lines;
  final Set<String> reach;
  final sites = <Site>[];
  final _counts = <String, int>{};

  bool _reaches(AstNode n) {
    final c = _Calls(_enclosingClass(n));
    n.accept(c);
    // Conservative instance-call superset: aliases/variables cannot hide these official
    // operations. False positives remain explicit, hashed review entries.
    final instance = RegExp(
      r'\.\s*(send|get|post|closeAndWait|cancelAndWait|prepare|inventory|enqueue|receipt)\s*\(',
    );
    return c.keys.any(reach.contains) || instance.hasMatch(n.toSource());
  }

  String _decl(AstNode n) => _declarationPath(n);

  void _add(AstNode n, String kind, String source) {
    final decl = _decl(n);
    final ordinal = _counts.update(
      '$decl#$kind',
      (v) => v + 1,
      ifAbsent: () => 0,
    );
    final hash = sha256
        .convert(utf8.encode('${_declarationSource(n)}\n$source'))
        .toString()
        .substring(0, 12);
    sites.add(
      Site(
        file,
        decl,
        ordinal,
        kind,
        hash,
        lines.getLocation(n.offset).lineNumber,
        n.offset,
      ),
    );
  }

  @override
  void visitMethodDeclaration(MethodDeclaration node) {
    final name = node.name.lexeme;
    final explicit = {
      '_setFailure',
      '_iosCleanup',
      '_reportCleanup',
      '_keepAliveTick',
    };
    final typedMessage =
        name == 'userMessage' &&
        (file.endsWith('/official_ios_transport.dart') ||
            file.endsWith('/safepeople_client_identity.dart'));
    final futureOwner =
        (file.endsWith('/maintenance_service.dart') &&
            name == 'startPhotoBackfill') ||
        (file.endsWith('/standalone_auth_service.dart') &&
            {'invalidateOperations', '_writeCredentials'}.contains(name)) ||
        (file.endsWith('/official_ios_transport.dart') &&
            {'_listen', '_failEngine', 'fail', 'cancel'}.contains(name)) ||
        (_enclosingClass(node) == '_VideoLoadQueue' && name == 'run');
    if (explicit.contains(name) || typedMessage || futureOwner) {
      _add(node.body, 'handler', node.toSource());
    }
    super.visitMethodDeclaration(node);
  }

  @override
  void visitConstructorDeclaration(ConstructorDeclaration node) {
    if (file.endsWith('/official_ios_transport.dart') &&
        _enclosingClass(node) == '_IosTask') {
      _add(node.body, 'handler', node.toSource());
    }
    super.visitConstructorDeclaration(node);
  }

  @override
  void visitFunctionDeclaration(FunctionDeclaration node) {
    if ({
      'isOfficialIosFailure',
      'officialFailureMessage',
      'officialIosFailureScope',
      'stopsOfficialIosRun',
      'isOfficialIosItemFailure',
      'officialIosFailureKind',
      'awaitOfficialIosCleanup',
      'rawBackfillProgress',
      'describeLoginFailure',
    }.contains(node.name.lexeme)) {
      _add(node.functionExpression.body, 'handler', node.toSource());
    }
    super.visitFunctionDeclaration(node);
  }

  @override
  void visitTryStatement(TryStatement n) {
    if (n.finallyBlock != null && _reaches(n.body)) {
      _add(n.finallyBlock!, 'reach-finally', n.toSource());
    }
    super.visitTryStatement(n);
  }

  @override
  void visitCatchClause(CatchClause n) {
    final t = n.parent;
    if (t is TryStatement && _reaches(t.body)) {
      _add(n, 'reach-catch', t.toSource());
    }
    super.visitCatchClause(n);
  }

  @override
  void visitMethodInvocation(MethodInvocation n) {
    final name = n.methodName.name;
    if (name == 'catchError' && n.target != null && _reaches(n.target!)) {
      _add(n, 'reach-catchError', n.toSource());
    }
    if (name == 'unawaited') {
      final a = n.argumentList.arguments;
      if (a.isNotEmpty && _reaches(a.first)) {
        _add(n, 'reach-unawaited', n.toSource());
      }
    }
    if (name == 'periodic' || name == 'Timer') {
      for (final a in n.argumentList.arguments) {
        if (a is FunctionExpression && a.body.isAsynchronous && _reaches(a)) {
          _add(n, 'reach-timer-async', a.toSource());
        }
      }
    }
    super.visitMethodInvocation(n);
  }

  @override
  void visitNamedExpression(NamedExpression n) {
    if (n.name.label.name == 'onError' &&
        n.parent?.parent != null &&
        _reaches(n.parent!.parent!)) {
      _add(n, 'reach-onError', n.toSource());
    }
    super.visitNamedExpression(n);
  }
}

List<Site> scan({String root = '.'}) {
  final out = <Site>[];
  final files =
      Directory('$root/lib')
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.dart'))
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));
  final parsed = {
    for (final f in files)
      f.path.replaceFirst('$root/', ''): parseString(
        content: f.readAsStringSync(),
        throwIfDiagnostics: false,
      ),
  };
  final reach = computeReach({
    for (final e in parsed.entries) e.key: e.value.unit,
  });
  for (final e in parsed.entries) {
    final src = File('$root/${e.key}').readAsStringSync();
    if (_roots.any((r) => src.contains("/$r'") || src.contains("'$r'"))) {
      final c = _Collector(e.key, e.value.lineInfo);
      e.value.unit.accept(c);
      out.addAll(c.sites);
    }
    final r = _ReachCollector(e.key, e.value.lineInfo, reach);
    e.value.unit.accept(r);
    out.addAll(r.sites);
  }
  // 같은 지점을 두 방법이 모두 잡으면 하나로 센다(파일+선언+본문 해시가 같은 것).
  final seen = <String>{};
  final unique = <Site>[];
  for (final site in out) {
    if (seen.add(
      '${site.file}#${site.offset}#${site.kind.replaceFirst('reach-', '')}',
    )) {
      unique.add(site);
    }
  }
  return unique;
}

/// 의도된 무시/별도 소유 — 지점별 이유·owner·검증 시험. id 는 file#선언#종류#순번#본문해시.
List<Map<String, String>> get _manifest => [
  for (final entry
      in jsonDecode(
            File(
              'test/tool/official_failure_inventory_manifest.json',
            ).readAsStringSync(),
          )
          as List)
    Map<String, String>.from(entry as Map),
];

class _TestNames extends RecursiveAstVisitor<void> {
  final names = <String>{};
  Iterable<Expression> _alternatives(Expression value) sync* {
    if (value is ConditionalExpression) {
      yield* _alternatives(value.thenExpression);
      yield* _alternatives(value.elseExpression);
    } else {
      yield value;
    }
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    if (['test', 'testWidgets'].contains(node.methodName.name) &&
        node.argumentList.arguments.isNotEmpty) {
      final argument = node.argumentList.arguments.first;
      final candidates = _alternatives(argument);
      for (final name in candidates) {
        if (name is SimpleStringLiteral) {
          final prefixes = <String>[];
          var literalGroups = true;
          for (AstNode? p = node.parent; p != null; p = p.parent) {
            if (p is MethodInvocation &&
                p.methodName.name == 'group' &&
                p.argumentList.arguments.isNotEmpty) {
              final label = p.argumentList.arguments.first;
              if (label is SimpleStringLiteral) {
                prefixes.insert(0, label.value);
              } else {
                literalGroups = false;
              }
            }
          }
          if (literalGroups) names.add([...prefixes, name.value].join(' '));
        }
      }
    }
    super.visitMethodInvocation(node);
  }
}

void main() {
  test(
    'every official-connection handling site is verified or explicitly owned',
    () {
      final found = {for (final s in scan()) s.id: s};
      if (Platform.environment['S4B_INVENTORY_EXPORT'] != null) {
        File(Platform.environment['S4B_INVENTORY_EXPORT']!).writeAsStringSync(
          jsonEncode([
            for (final s in found.values)
              {'id': s.id, 'file': s.file, 'line': s.line},
          ]),
        );
      }
      final listed = {for (final m in _manifest) m['id']!: m};
      final unlisted = found.keys.where((k) => !listed.containsKey(k)).toList()
        ..sort();
      final stale = listed.keys.where((k) => !found.containsKey(k)).toList()
        ..sort();
      expect(
        unlisted,
        isEmpty,
        reason:
            '새 지점이거나 본문이 바뀌었어요. 오류의 종류·안내를 보존하게 고치거나(rethrow·'
            'isOfficialIosFailure 등), 이유·owner·시험과 함께 목록에 올리세요:\n'
            '${unlisted.map((k) => '${found[k]!.file}:${found[k]!.line}  $k').join('\n')}',
      );
      expect(stale, isEmpty, reason: '목록에만 있는 지점(사라졌거나 본문이 바뀜): $stale');
    },
  );

  test('every manifest entry names a reason, an owner and an existing test', () {
    final tests = <String, Set<String>>{};
    for (final f
        in Directory('test')
            .listSync(recursive: true)
            .whereType<File>()
            .where((f) => f.path.endsWith('.dart'))) {
      final visitor = _TestNames();
      parseString(
        content: f.readAsStringSync(),
        throwIfDiagnostics: false,
      ).unit.accept(visitor);
      tests[f.path] = visitor.names;
    }
    for (final m in _manifest) {
      expect(m['reason'], isNotEmpty, reason: m['id']);
      expect(m['owner'], isNotEmpty, reason: m['id']);
      for (final suffix in ['', if (m.containsKey('test2')) '2']) {
        final test = m['test$suffix'] ?? '';
        expect(test, isNotEmpty, reason: m['id']);
        expect(
          tests[m['testFile$suffix']] ?? <String>{},
          contains(test),
          reason:
              'no such exact test name in ${m['testFile$suffix']} for ${m['id']}: $test',
        );
      }
    }
    // 파일 전체 예외 금지: 같은 파일의 항목이 지점 id 로만 구별된다.
    expect(_manifest.map((m) => m['id']).toSet().length, _manifest.length);
  });
  test('formatter calls never remove catch bodies from the inventory', () {
    final src =
        "import 'official_ios_failure.dart'; class A { void f() { try { StandaloneAuthService.relogin(); } catch(e) { officialFailureMessage(e, fallback:''); } } } class B { void f() { try { StandaloneAuthService.relogin(); } catch(e) { officialFailureMessage(e, fallback:''); } } }";
    final parsed = parseString(content: src);
    final c = _Collector('lib/probe.dart', parsed.lineInfo);
    parsed.unit.accept(c);
    expect(c.sites, hasLength(2));
    expect(c.sites.map((s) => s.decl).toSet(), {'A.f', 'B.f'});
    expect(c.sites.map((s) => s.id).toSet(), hasLength(2));
  });
  test(
    'replacing the real login rethrow with a discarded formatter changes inventory',
    () {
      final temp = Directory.systemTemp.createTempSync(
        'ios-inventory-mutation-',
      );
      try {
        final file = File(
          '${temp.path}/lib/services/standalone_auth_service.dart',
        );
        file.parent.createSync(recursive: true);
        final original = File(
          'lib/services/standalone_auth_service.dart',
        ).readAsStringSync();
        file.writeAsStringSync(original);
        final before = scan(root: temp.path).map((s) => s.id).toSet();
        final marker = original.indexOf('// 아이폰의 공식 연결 실패(전송 오류·지원 대기)는');
        expect(marker, greaterThanOrEqualTo(0));
        final start = original.indexOf(
          'if (isOfficialIosFailure(e)) rethrow;',
          marker,
        );
        expect(start, greaterThanOrEqualTo(marker));
        file.writeAsStringSync(
          original.replaceRange(
            start,
            start + 'if (isOfficialIosFailure(e)) rethrow;'.length,
            "officialFailureMessage(e, fallback:''); return '';",
          ),
        );
        final after = scan(root: temp.path).map((s) => s.id).toSet();
        expect(after.difference(before), isNotEmpty);
        expect(before.difference(after), isNotEmpty);
      } finally {
        temp.deleteSync(recursive: true);
      }
    },
  );
  test(
    'a newly added catch remains visible even when it discards a formatter',
    () {
      final temp = Directory.systemTemp.createTempSync(
        'ios-inventory-new-catch-',
      );
      try {
        final file = File('${temp.path}/lib/probe.dart');
        file.parent.createSync(recursive: true);
        file.writeAsStringSync(
          "import 'services/official_ios_failure.dart'; void f(){ try { StandaloneAuthService.relogin(); } catch(e){ officialFailureMessage(e, fallback:''); } }",
        );
        expect(scan(root: temp.path), isNotEmpty);
      } finally {
        temp.deleteSync(recursive: true);
      }
    },
  );
  test('test-name validation uses real declarations and complete names', () {
    final v = _TestNames();
    parseString(
      content:
          "void main(){ final text=\"test('forged', () {})\"; /* test('comment', () {}) */ group('owner', () { test('real name', () {}); }); }",
    ).unit.accept(v);
    expect(v.names, {'owner real name'});
    expect(v.names.contains('real'), isFalse);
  });
  test(
    'an early return outside a preserved catch still changes its context hash',
    () {
      List<Site> collect(String body) {
        final r = parseString(content: "class A { void f() { $body } }");
        final c = _Collector('lib/probe.dart', r.lineInfo);
        r.unit.accept(c);
        return c.sites;
      }

      const original =
          "try { StandaloneAuthService.relogin(); } catch(e) { rethrow; }";
      final before = collect(original);
      final after = collect('return; $original');
      expect(before, hasLength(1));
      expect(after, hasLength(1));
      expect(after.single.id, isNot(before.single.id));
    },
  );
}
