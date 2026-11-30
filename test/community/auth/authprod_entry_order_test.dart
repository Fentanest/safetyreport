import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart' show AuthCommitFenceBindings;
import 'package:safetyreport/community/auth/auth_control_adapters.dart' show registerM1fAuthProduct;

// Structural entry guards complement the runtime bootstrap/controller tests.
// Ignore comments/literals so imports, helper declarations and prose cannot
// stand in for a registration executed by the actual entry body.
String _code(String source) {
  final out = source.split('');
  void blank(int start, int end) {
    for (var n = start; n < end; n++) {
      if (out[n] != '\n') out[n] = ' ';
    }
  }

  var i = 0;
  while (i < source.length) {
    final start = i;
    if (source.startsWith('//', i)) {
      final end = source.indexOf('\n', i);
      i = end < 0 ? source.length : end;
      blank(start, i);
    } else if (source.startsWith('/*', i)) {
      i += 2;
      var depth = 1;
      while (i < source.length && depth > 0) {
        if (source.startsWith('/*', i)) {
          depth++;
          i += 2;
        } else if (source.startsWith('*/', i)) {
          depth--;
          i += 2;
        } else {
          i++;
        }
      }
      blank(start, i);
    } else if (source[i] == "'" || source[i] == '"') {
      final quote = source[i];
      final triple = source.startsWith(quote * 3, i);
      final delimiter = triple ? quote * 3 : quote;
      final raw = i > 0 && source[i - 1] == 'r';
      i += delimiter.length;
      while (i < source.length) {
        if (source.startsWith(delimiter, i)) {
          i += delimiter.length;
          break;
        }
        if (!raw && source[i] == '\\' && i + 1 < source.length) {
          i += 2;
        } else {
          i++;
        }
      }
      blank(start, i);
    } else {
      i++;
    }
  }
  return out.join();
}

String _body(String source, String name) {
  final code = _code(source);
  final declaration = RegExp(
    r'\b(?:Future\s*<\s*(?:void|Future<void> Function\(\)\?)\s*>|void)\s+' + RegExp.escape(name) + r'\s*\(',
  ).firstMatch(code);
  if (declaration == null) throw StateError('missing entry $name');
  var i = declaration.end, depth = 1;
  while (i < code.length && depth != 0) {
    if (code[i] == '(') depth++;
    if (code[i] == ')') depth--;
    i++;
  }
  final start = code.indexOf('{', i);
  if (start < 0) throw StateError('missing body $name');
  i = start + 1;
  depth = 1;
  while (i < code.length && depth != 0) {
    if (code[i] == '{') depth++;
    if (code[i] == '}') depth--;
    i++;
  }
  if (depth != 0) throw StateError('unclosed body $name');
  return code.substring(start + 1, i - 1).replaceAll(RegExp(r'\s+'), '');
}

void _before(String body, String registration, String entrance) {
  final installed = body.indexOf(registration),
      entered = body.indexOf(entrance);
  expect(installed, greaterThanOrEqualTo(0), reason: 'missing $registration');
  expect(entered, greaterThanOrEqualTo(0), reason: 'missing $entrance');
  expect(
    installed,
    lessThan(entered),
    reason: '$registration before $entrance',
  );
}

void _productionOrder(String source) {
  final main = _body(source, 'main');
  // 새 구조: 앱 진입은 공통 원 delegate(registerM1fAuthProduct) 하나만 등록한다. 소비자
  // (businessUnits·sessionTransitions)는 그 bootstrap 결과로 설치된다(auth_product_lifecycle).
  _before(main, 'registerM1fAuthProduct(', 'await_mainWithoutWorkLog()');
  _before(main, 'await_mainWithoutWorkLog()', 'unawaited(startSharing())');
  final startup = _body(source, '_mainWithoutWorkLog');
  _before(startup, 'runApp(constStartupLoadingApp())', 'awaitreportProvider.init()');
  _before(startup, 'child:constSafetyReportApp()', 'return()=>CommunityAssembly.startForeground(');
}

void _stagingOrder(String source) {
  final installer = _body(source, 'registerStagingAuthProduct');
  // 제품 진입(main.dart)과 같은 등록 하나. 캠페인 소비자 등록은 폐지됐다(aec58c30).
  expect(installer, contains('registerM1fAuthProduct('));
  final main = _body(source, 'main');
  for (final entrance in [
    'awaitauth.load();',
    'awaitenterStagingApp(openStore:CommunityStore.open);',
  ]) {
    _before(main, 'registerStagingAuthProduct();', entrance);
  }
  _before(main, '_configure();', 'registerStagingAuthProduct();');
  for (final entry in [
    'communityBackgroundMain',
    'notificationBackgroundMain',
  ]) {
    _before(
      _body(source, entry),
      'registerStagingAuthProduct();',
      'awaitproduction.$entry();',
    );
  }
}

void main() {
  final production = File('lib/main.dart').readAsStringSync();
  final staging = File('lib/staging_main.dart').readAsStringSync();

  test(
    'P3-3 app entry installs before startup handoff and awaited auth load',
    () {
      _productionOrder(production);
    },
  );
  test(
    'P3-3 staging entry installs before load/login; workers before delegation',
    () {
      _stagingOrder(staging);
    },
  );
  test('P3-3 guards reject registration moved after startup/load', () {
    for (final call in [
      'registerM1fAuthProduct(openStore: openCommunityStoreForBackground);',
    ]) {
      final moved = production
          .replaceFirst(call, '')
          .replaceFirst(
            'final startSharing = await _mainWithoutWorkLog();',
            'final startSharing = await _mainWithoutWorkLog();\n  $call',
          );
      // Valid Dart order regression: registration runs after the awaited startup.
      expect(() => _productionOrder(moved), throwsA(isA<TestFailure>()));
    }
    final moved = staging
        .replaceFirst(
          '  registerStagingAuthProduct();\n  final readiness',
          '  final readiness',
        )
        .replaceFirst(
          '  await auth.load();',
          '  await auth.load();\n  registerStagingAuthProduct();',
        );
    expect(() => _stagingOrder(moved), throwsA(isA<TestFailure>()));
  });
  test(
    'P3-3 declarations/comments/literals cannot substitute for entry registration',
    () {
      final missing = production.replaceFirst(
        '  registerM1fAuthProduct(openStore: openCommunityStoreForBackground);',
        "  // registerM1fAuthProduct(openStore: x);\n  final ignored = 'registerM1fAuthProduct(';",
      );
      expect(missing, isNot(production), reason: '변이가 실제로 적용돼야 한다');
      expect(() => _productionOrder(missing), throwsA(isA<TestFailure>()));
      final helperOnly = staging.replaceFirst(
        '  registerStagingAuthProduct();\n  final readiness',
        '  final readiness',
      );
      expect(() => _stagingOrder(helperOnly), throwsA(isA<TestFailure>()));
      for (final entry in [
        'communityBackgroundMain',
        'notificationBackgroundMain',
      ]) {
        final removed = staging.replaceFirst(
          '  registerStagingAuthProduct();\n  await production.$entry();',
          '  await production.$entry();',
        );
        expect(() => _stagingOrder(removed), throwsA(isA<TestFailure>()));
      }
      for (final call in [
        'registerM1fAuthProduct(\n    openStore: openStore ?? openCommunityStoreForBackground,\n  );',
      ]) {
        expect(
          () => _stagingOrder(staging.replaceFirst(call, '')),
          throwsA(isA<TestFailure>()),
        );
      }
    },
  );

  test('P3-3 the entry registration installs the product bootstrap binding (value)', () {
    final previous = AuthCommitFenceBindings.productBootstrap;
    addTearDown(() => AuthCommitFenceBindings.productBootstrap = previous);
    AuthCommitFenceBindings.productBootstrap = null;
    registerM1fAuthProduct(openStore: () async => null);
    expect(AuthCommitFenceBindings.productBootstrap, isNotNull);
  });
}
