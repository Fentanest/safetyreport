// ignore_for_file: depend_on_referenced_packages
import 'dart:convert';
import 'dart:io';

import 'package:analyzer/dart/analysis/analysis_context_collection.dart';
import 'package:analyzer/dart/analysis/results.dart';
import 'package:analyzer/dart/analysis/session.dart';
import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/dart/element/element.dart';
import 'package:analyzer/file_system/overlay_file_system.dart';
import 'package:analyzer/file_system/physical_file_system.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:safetyreport/community/campaign/control/control_recovery_types.dart';
import 'package:safetyreport/community/campaign/control/legacy_producer_inventory.dart';
import 'package:safetyreport/services/control_bootstrap_inspection.dart';
import 'package:safetyreport/community/gate/status_verification.dart';

// Resolve keys where they are written. A wildcard represents only a dynamic
// component within a source-derived prefix or suffix, not an entire key.
const _component = '§';
final _rawWrite = RegExp(
  r'''\b(?:insert(?:\s+or\s+\w+)?\s+into|replace\s+into|update)\s+["`\[]?meta\b''',
  caseSensitive: false,
);
const _samples = [
  'fixture',
  '0000000000000000',
  '00000000000000000000000000000000',
  '0000000000000000000000000000000000000000000000000000000000000000',
  '550e8400-e29b-41d4-a716-446655440000',
];

Iterable<String> _expand(String pattern) sync* {
  final offset = pattern.indexOf(_component);
  if (offset < 0) {
    yield pattern;
    return;
  }
  for (final value in _samples) {
    yield* _expand(pattern.replaceRange(offset, offset + 1, value));
  }
}

bool _recognized(String key) =>
    classifyLegacyProducerRows(
      meta: {key: null},
      knownMeta: (key) =>
          knownCommunityMetaKeysForIntake.contains(key) ||
          knownCommunityMetaPrefixesForIntake.any(key.startsWith) ||
          key.startsWith('ownership_upload:'),
      leases: const [],
      collectedSql: const {},
      failedCollectedReads: const {},
      knownLease: (_) => false,
    ).unclassified ==
    RecoveryIntakeReadStatus.absent;

// A write that resolves to no known key family is a failure. Shared with the
// negative control so the detector and its assertions cannot drift apart.
bool _wouldFail(String? key) =>
    !(key != null &&
        key.replaceAll(_component, '').isNotEmpty &&
        _expand(key).any(_recognized));

class _Returns extends RecursiveAstVisitor<void> {
  final values = <Expression>[];

  @override
  void visitReturnStatement(ReturnStatement node) {
    final value = node.expression;
    if (value != null && value is! NullLiteral) values.add(value);
  }
}

Expression? _returned(FunctionBody body) {
  if (body is ExpressionFunctionBody) return body.expression;
  final returns = _Returns();
  body.accept(returns);
  return returns.values.singleOrNull;
}

// Mirror _MetaWrites without an element model. Any file this accepts is a
// superset of the files that can contain a write site, so resolving only
// these files loses no checks. A bare `setMeta` call is accepted even when the
// receiver spells `LocalDbService`: a getter/inherited field/pattern/catch
// binding with that name can still resolve to `CommunityStore.setMeta`, so
// excluding it here silently skipped real write sites. `_MetaWrites` resolves
// the element and drops the genuinely static `LocalDbService.setMeta` call.
class _PotentialWrite extends RecursiveAstVisitor<void> {
  bool found = false;

  bool get mayWrite => found;

  @override
  void visitMethodInvocation(MethodInvocation node) {
    if (found) return;
    final method = node.methodName.name;
    final args = node.argumentList.arguments;
    final first = args.firstOrNull;
    if (method == 'setMeta' ||
        (const {'rawInsert', 'rawUpdate', 'execute'}.contains(method) &&
            first is StringLiteral &&
            _rawWrite.hasMatch(first.stringValue ?? first.toSource())) ||
        ((method == 'insert' || method == 'update') &&
            first is SimpleStringLiteral &&
            first.value == 'meta')) {
      found = true;
    }
    super.visitMethodInvocation(node);
  }
}

bool _mayWriteMeta(String content) {
  final unit = parseString(content: content, throwIfDiagnostics: false).unit;
  final potential = _PotentialWrite();
  unit.accept(potential);
  return potential.mayWrite;
}

class _KeySource {
  _KeySource(this.session, this._libraries);

  final AnalysisSession session;
  final Map<LibraryElement, Future<ResolvedLibraryResult?>> _libraries;

  Future<ResolvedLibraryResult?> _resolved(LibraryElement library) =>
      _libraries.putIfAbsent(library, () async {
        final resolved = await session.getResolvedLibraryByElement(library);
        return resolved is ResolvedLibraryResult ? resolved : null;
      });

  Future<String?> read(
    Expression? expression, [
    Set<Element> seen = const {},
  ]) async {
    switch (expression) {
      case SimpleStringLiteral(:final value):
        return value;
      case AdjacentStrings(:final strings):
        return (await Future.wait(
          strings.map((part) => read(part, seen)),
        )).map((part) => part ?? _component).join();
      case StringInterpolation(:final elements):
        final key = StringBuffer();
        for (final part in elements) {
          switch (part) {
            case InterpolationString(:final value):
              key.write(value);
            case InterpolationExpression(:final expression):
              key.write(await read(expression, seen) ?? _component);
          }
        }
        return key.toString();
      case ParenthesizedExpression(:final expression):
        return read(expression, seen);
      case PostfixExpression(:final operand):
        return read(operand, seen);
      case AsExpression(:final expression):
        return read(expression, seen);
      case AwaitExpression(:final expression):
        return read(expression, seen);
      case null:
        return null;
      default:
        var element = switch (expression) {
          SimpleIdentifier(:final element) => element,
          PrefixedIdentifier(:final identifier) => identifier.element,
          PropertyAccess(:final propertyName) => propertyName.element,
          MethodInvocation(:final methodName) => methodName.element,
          _ => null,
        };
        if (element is PropertyAccessorElement && element.isOriginVariable) {
          element = element.variable;
        }
        if (element is VariableElement) {
          final value = element.computeConstantValue()?.toStringValue();
          if (value != null) return value;
        }
        final library = element?.library;
        if (element == null ||
            library == null ||
            seen.contains(element) ||
            !library.uri.toString().startsWith('package:safetyreport/')) {
          return null;
        }
        final resolved = await _resolved(library);
        final declared = resolved
            ?.getFragmentDeclaration(element.firstFragment)
            ?.node;
        final initializer = switch (declared) {
          VariableDeclaration(:final initializer) => initializer,
          FunctionDeclaration(:final functionExpression) => _returned(
            functionExpression.body,
          ),
          MethodDeclaration(:final body) => _returned(body),
          _ => null,
        };
        return read(initializer, {...seen, element});
    }
  }
}

class _MetaWrites extends RecursiveAstVisitor<void> {
  final sites = <(MethodInvocation, Expression?)>[];
  final calls = <MethodInvocation>[];

  @override
  void visitMethodInvocation(MethodInvocation node) {
    calls.add(node);
    final args = node.argumentList.arguments;
    final method = node.methodName.name;
    if (method == 'setMeta' &&
        node.methodName.element?.enclosingElement?.name == 'CommunityStore') {
      sites.add((node, args.firstOrNull));
    }
    final first = args.firstOrNull;
    if (const {'rawInsert', 'rawUpdate', 'execute'}.contains(method) &&
        first is StringLiteral &&
        _rawWrite.hasMatch(first.stringValue ?? first.toSource())) {
      sites.add((node, null));
    }
    if ((method == 'insert' || method == 'update') &&
        args.firstOrNull is SimpleStringLiteral &&
        (args.first as SimpleStringLiteral).value == 'meta') {
      final owner = node.thisOrAncestorOfType<MethodDeclaration>();
      // CommunityStore.setMeta forwards the key supplied at each scanned call.
      if (!(owner?.name.lexeme == 'setMeta' &&
          owner
                  ?.thisOrAncestorOfType<ClassDeclaration>()
                  ?.namePart
                  .typeName
                  .lexeme ==
              'CommunityStore')) {
        final values = args[1];
        final entries = values is SetOrMapLiteral
            ? values.elements.whereType<MapLiteralEntry>()
            : const <MapLiteralEntry>[];
        final key = entries
            .where(
              (entry) =>
                  entry.key is SimpleStringLiteral &&
                  (entry.key as SimpleStringLiteral).value == 'key',
            )
            .singleOrNull
            ?.value;
        // Updating an existing row's value alone creates no new key.
        if (method == 'insert' || key != null) sites.add((node, key));
      }
    }
    super.visitMethodInvocation(node);
  }
}

// These writers forward a caller's key across a parameter, a SQLite query or
// the sync worker's message. Trace those three boundaries to their sources.
Future<String?> _forwardedKey(
  String root,
  _KeySource source,
  _MetaWrites writes,
  MethodInvocation call,
  Expression? expression,
) async {
  final method = call.thisOrAncestorOfType<MethodDeclaration>()?.name.lexeme;
  if (method == '_markV3Active' && expression?.toSource() == 'scopeKey') {
    final caller = writes.calls
        .where((node) => node.methodName.name == method)
        .singleOrNull;
    return source.read(caller?.argumentList.arguments.firstOrNull);
  }
  final function = call
      .thisOrAncestorOfType<FunctionDeclaration>()
      ?.name
      .lexeme;
  if (function == 'confirmDeletion' &&
      expression?.toSource() == "row['key'] as String") {
    final lookup = writes.calls
        .where(
          (node) =>
              node.thisOrAncestorOfType<FunctionDeclaration>()?.name.lexeme ==
                  function &&
              node.methodName.name == 'rawQuery' &&
              node.argumentList.arguments.firstOrNull is SimpleStringLiteral &&
              (node.argumentList.arguments.first as SimpleStringLiteral)
                      .value ==
                  'SELECT key, value FROM meta WHERE key LIKE ?',
        )
        .singleOrNull;
    final args = lookup?.argumentList.arguments.lastOrNull;
    final like = args is ListLiteral
        ? await source.read(args.elements.singleOrNull as Expression?)
        : null;
    if (like?.endsWith('%') == true) {
      return '${like!.substring(0, like.length - 1)}$_component';
    }
  }
  if (expression?.toSource() == r"'$catchupKey:collected:$cNo'") {
    final caller = await source.session.getResolvedUnit(
      '$root/lib/community/upload/share_upload_defaults.dart',
    );
    if (caller is ResolvedUnitResult) {
      final defaults = _MetaWrites();
      caller.unit.accept(defaults);
      final argument = defaults.calls
          .expand(
            (node) => node.argumentList.arguments.whereType<NamedExpression>(),
          )
          .where((arg) => arg.name.label.name == 'catchupKey')
          .singleOrNull;
      final job = await source.read(argument?.expression);
      if (job != null) return '$job:collected:$_component';
    }
  }
  return null;
}

String _dartSdkPath(String root) {
  final configuration = File('$root/.dart_tool/package_config.json');
  final packages =
      (jsonDecode(configuration.readAsStringSync()) as Map)['packages']
          as List;
  final flutter = packages.cast<Map>().singleWhere(
    (row) => row['name'] == 'flutter',
  );
  final flutterPackage = configuration.uri
      .resolve(flutter['rootUri'] as String)
      .toFilePath();
  return p.normalize(p.join(flutterPackage, '../..', 'bin/cache/dart-sdk'));
}

const _negativeControlSource = '''
import 'package:sqflite/sqflite.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/services/local_db_service.dart';

const indirectKey = 'unclassified_indirect';

class StoreScope {
  StoreScope(this._s);
  final CommunityStore _s;
  CommunityStore get LocalDbService => _s;

  Future<void> write() async {
    // A bare `LocalDbService` resolving to this instance getter was skipped by
    // the removed static-name prefilter exclusion.
    await LocalDbService.setMeta('unclassified_getter_shadow', 'v');
  }
}

Future<void> run(
  CommunityStore store,
  DatabaseExecutor db,
) async {
  final s = store;
  await store.setMeta('unclassified_direct', 'v');
  await s.setMeta('unclassified_alias', 'v');
  await store.setMeta(indirectKey, 'v');
  await db.insert('meta', {'key': 'unclassified_insert', 'value': 'v'});
  await db.rawInsert(
    'INSERT INTO meta (key, value) VALUES (?, ?)',
    ['unclassified_raw', 'v'],
  );
  await LocalDbService.setMeta('unclassified_localdb', 'v');
  await StoreScope(store).write();
}
''';

late final String _root;
late final String _negativeControlPath;
late final AnalysisContextCollection _analysis;
final _libraryCache = <LibraryElement, Future<ResolvedLibraryResult?>>{};
final _unitCache = <String, ResolvedUnitResult>{};

Future<ResolvedUnitResult?> _resolveUnit(
  AnalysisSession session,
  String path,
) async {
  final cached = _unitCache[path];
  if (cached != null) return cached;
  final lib = await session.getResolvedLibrary(path);
  if (lib is ResolvedLibraryResult) {
    _libraryCache.putIfAbsent(lib.element, () => Future.value(lib));
    for (final unit in lib.units) {
      _unitCache[unit.path] = unit;
    }
    return _unitCache[path] ?? lib.unitWithPath(path);
  }
  final unit = await session.getResolvedUnit(path);
  if (unit is ResolvedUnitResult) {
    _unitCache[path] = unit;
    return unit;
  }
  return null;
}

void main() {
  setUpAll(() {
    _root = Directory.current.absolute.path;
    _negativeControlPath =
        '$_root/lib/__meta_inventory_negative_control_virtual.dart';
    final overlay = OverlayResourceProvider(PhysicalResourceProvider.INSTANCE);
    overlay.setOverlay(
      _negativeControlPath,
      content: _negativeControlSource,
      modificationStamp: 0,
    );
    _analysis = AnalysisContextCollection(
      includedPaths: ['$_root/lib'],
      resourceProvider: overlay,
      sdkPath: _dartSdkPath(_root),
    );
  });

  tearDownAll(() async {
    await _analysis.dispose();
  });

  test('community meta writers belong to the legacy intake inventory', () async {
    final root = _root;
    final postBind =
        (jsonDecode(
                  File(
                    '$root/contracts/campaign-control-v2/post-bind-meta.json',
                  ).readAsStringSync(),
                )
                as Map)['keys']
            as Map;
    final accountChange = (jsonDecode(File(
      '$root/contracts/campaign-control-v2/account-change-recovery-meta.json',
    ).readAsStringSync()) as Map)['keys'] as Map;
    final observedAccountChange = <String>{};
    final observedPostBind = <String>{};
    final verification = (jsonDecode(File(
      '$root/contracts/campaign-control-v2/status-verification-meta.json',
    ).readAsStringSync()) as Map)['keys'] as Map;
    // Add a key here only with all three probes. The adoption intake test
    // sends actual transient status failures through the writer, then reads
    // both adoption and bootstrap. The D422 intake test checks all its formats.
    expect(verification.keys, unorderedEquals([statusVerificationKey]));
    final observedVerification = <String>{};
    final failures = <String>[];
    var checked = 0;
    var resolved = 0;
    for (final file in Directory(
      '$root/lib',
    ).listSync(recursive: true).whereType<File>()) {
      if (!file.path.endsWith('.dart') || file.path.endsWith('.g.dart')) {
        continue;
      }
      final source = file.readAsStringSync();
      if (!source.contains('setMeta') &&
          !source.contains("'meta'") &&
          !source.contains('"meta"') &&
          !_rawWrite.hasMatch(source)) {
        continue;
      }
      // Parsing is far cheaper than resolving, and this drops files that only
      // mention these words without an actual write call.
      if (!_mayWriteMeta(source)) continue;
      resolved++;
      final session = _analysis.contextFor(file.path).currentSession;
      final unit = await _resolveUnit(session, file.path);
      expect(unit, isA<ResolvedUnitResult>(), reason: file.path);
      final writes = _MetaWrites();
      unit!.unit.accept(writes);
      final keySource = _KeySource(session, _libraryCache);
      for (final (call, expression) in writes.sites) {
        checked++;
        final key =
            await _forwardedKey(root, keySource, writes, call, expression) ??
            await keySource.read(expression);
        if (accountChange[key] case final Map keyRecord) {
          expect(keyRecord['intake'], 'purpose-checked-only');
          expect(_recognized(key!), isFalse, reason: key);
          expect(p.relative(file.path, from: root), keyRecord['writer']);
          observedAccountChange.add(key);
          continue;
        }
        if (postBind[key] case final Map keyRecord) {
          expect(keyRecord['phase'], 'completed-d422');
          expect(keyRecord['intake'], 'unclassified');
          expect(keyRecord['formats'], {
            '1': 'kakao-required',
            '2': 'no-denial-active-writer-maintenance',
          });
          expect(_recognized(key!), isFalse, reason: key);
          expect(p.relative(file.path, from: root), keyRecord['writer']);
          observedPostBind.add(key);
          continue;
        }
        if (verification[key] case final Map keyRecord) {
          expect(keyRecord['intake'], 'd422-operational-only');
          expect(keyRecord['baseline'], 'excluded');
          expect(keyRecord['readers'], {
            'legacy-adoption': 'absent-before-bound-authority',
            'bootstrap': 'absent-before-bound-authority',
            'd422': 'accepts-operational-state',
          });
          expect(keyRecord['formats'], [
            'pending:<uuid>', 'confirmed:<uuid>', 'probe-wait:<observed>',
          ]);
          expect(_recognized(key!), isFalse, reason: key);
          expect(p.relative(file.path, from: root), keyRecord['writer']);
          observedVerification.add(key);
          continue;
        }
        if (!_wouldFail(key)) continue;
        final line = unit.lineInfo.getLocation(call.offset).lineNumber;
        failures.add(
          '${file.path.substring(root.length + 1)}:$line ${expression?.toSource()} -> $key',
        );
      }
    }
    expect(resolved, greaterThan(30));
    expect(checked, greaterThan(20));
    expect(observedPostBind, unorderedEquals(postBind.keys));
    expect(observedVerification, unorderedEquals(verification.keys));
    expect(observedAccountChange, unorderedEquals(accountChange.keys));
    expect(
      failures,
      isEmpty,
      reason: 'Every write must resolve to a known key family',
    );
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('negative control: every unclassified writer form is detected', () async {
    final path = _negativeControlPath;
    final session = _analysis.contextFor(path).currentSession;
    final unit = await _resolveUnit(session, path);
    expect(unit, isA<ResolvedUnitResult>(), reason: path);
    final writes = _MetaWrites();
    unit!.unit.accept(writes);

    // 3x CommunityStore.setMeta (direct, alias receiver, indirect constant),
    // a getter-shadow `LocalDbService.setMeta`, insert('meta', ...) and
    // rawInsert('INSERT INTO meta ...').
    expect(writes.sites, hasLength(6));
    // The genuinely static `LocalDbService.setMeta` is not a CommunityStore
    // write, but the getter shadow that resolves to CommunityStore must be.
    expect(
      writes.sites.where(
        (site) => site.$1.toSource().contains('unclassified_localdb'),
      ),
      isEmpty,
    );
    expect(
      writes.sites.where(
        (site) => site.$1.toSource().contains('unclassified_getter_shadow'),
      ),
      hasLength(1),
    );

    final source = _KeySource(session, _libraryCache);
    final keys = <String?>{};
    for (final (_, expression) in writes.sites) {
      keys.add(await source.read(expression));
    }
    expect(keys, {
      'unclassified_direct',
      'unclassified_alias',
      'unclassified_indirect',
      'unclassified_insert',
      'unclassified_getter_shadow',
      null,
    });
    // Each unclassified key would become a failure row in the main scan.
    for (final (_, expression) in writes.sites) {
      final key = await source.read(expression);
      if (key != null) {
        expect(_recognized(key), isFalse, reason: key);
      }
      expect(_wouldFail(key), isTrue, reason: '$key');
    }
    expect(keys, isNot(contains('unclassified_localdb')));
    // A bare LocalDbService.setMeta is now accepted by the prefilter: a
    // getter/inherited field/pattern/catch binding may resolve it to a
    // CommunityStore write, so only the element-aware scan may drop it.
    expect(
      _mayWriteMeta(
        "Future<void> f() async { await LocalDbService.setMeta('k', 'v'); }",
      ),
      isTrue,
    );
    expect(
      _mayWriteMeta(
        "class H { H(this._s); final CommunityStore _s; CommunityStore get LocalDbService => _s; }\n"
        "Future<void> f(H h) async { await h.LocalDbService.setMeta('k', 'v'); }",
      ),
      isTrue,
    );
    expect(
      _mayWriteMeta(
        "class H {\n"
        "  H(this._s);\n"
        "  final CommunityStore _s;\n"
        "  CommunityStore get LocalDbService => _s;\n"
        "  Future<void> f() async { await LocalDbService.setMeta('k', 'v'); }\n"
        "}",
      ),
      isTrue,
    );
    expect(
      _mayWriteMeta(
        "Future<void> f(CommunityStore s) async { final LocalDbService = s; await LocalDbService.setMeta('k', 'v'); }",
      ),
      isTrue,
    );
  }, timeout: const Timeout(Duration(minutes: 2)));
}
