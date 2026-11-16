import 'dart:convert';
import 'dart:io';

import 'package:analyzer/dart/analysis/analysis_context_collection.dart';
import 'package:analyzer/dart/analysis/results.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/dart/element/element.dart';
import 'package:analyzer/dart/element/type.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

const _operations = {
  'legacyPublicDirectory',
  'writeAsBytes',
  'writeAsBytesSync',
  'writeAsString',
  'writeAsStringSync',
  'openWrite',
  'open',
  'openSync',
  'writeFrom',
  'writeFromSync',
  'writeString',
  'writeStringSync',
  'writeByte',
  'writeByteSync',
  'add',
  'addStream',
  'write',
  'writeln',
  'writeAll',
  'flush',
  'flushSync',
  'truncate',
  'truncateSync',
  'rename',
  'renameSync',
  'copy',
  'copySync',
  'create',
  'createSync',
  'createTemp',
  'createTempSync',
  'delete',
  'deleteSync',
  'setLastModified',
  'setLastModifiedSync',
  'setLastAccessed',
  'setLastAccessedSync',
  'lock',
  'lockSync',
};
const _unambiguous = {
  'writeAsBytes',
  'writeAsBytesSync',
  'writeAsString',
  'writeAsStringSync',
  'openWrite',
  'writeFrom',
  'writeFromSync',
  'rename',
  'renameSync',
  'copySync',
  'createTemp',
  'createTempSync',
  'truncate',
  'truncateSync',
  'writeByte',
  'writeByteSync',
};

class FileWriteUse {
  FileWriteUse(
    this.path,
    this.symbol,
    this.operation,
    this.code,
    this.line, {
    this.isMutation = true,
  });
  final bool isMutation;
  final String path, symbol, operation, code;
  final int line;
  String get digest => sha256
      .convert(utf8.encode(code.replaceAll(RegExp(r'\s+'), ' ')))
      .toString();
  String get key => '$path|$symbol|$operation|$digest';
  Map<String, Object> toJson() => {
    'path': path,
    'symbol': symbol,
    'operation': operation,
    'sha256': digest,
    'line': line,
    'code': code,
    'file_mutation': isMutation,
  };
  @override
  String toString() => '$path:$line $symbol $operation';
}

class _DartWrites extends RecursiveAstVisitor<void> {
  _DartWrites(this.path, this.result);
  final String path;
  final ResolvedUnitResult result;
  final uses = <FileWriteUse>[];
  bool _ioType(DartType? type) =>
      type is InterfaceType &&
      ([type, ...type.allSupertypes].any(
        (t) =>
            t.element.library.uri.toString() == 'dart:io' &&
            const {
              'File',
              'Directory',
              'FileSystemEntity',
              'IOSink',
              'RandomAccessFile',
            }.contains(t.element.name),
      ));

  bool _networkSink(DartType? type) =>
      type is InterfaceType &&
      [type, ...type.allSupertypes].any(
        (t) =>
            t.element.library.uri.scheme == 'dart' &&
            const {
              'HttpClientRequest',
              'HttpResponse',
              'Socket',
              'RawSocket',
              'Stdout',
            }.contains(t.element.name),
      );

  String _symbol(AstNode node) {
    String? function;
    String? owner;
    for (var parent = node.parent; parent != null; parent = parent.parent) {
      if (function == null && parent is MethodDeclaration) {
        function = parent.name.lexeme;
      }
      if (function == null && parent is FunctionDeclaration) {
        function = parent.name.lexeme;
      }
      if (function == null && parent is ConstructorDeclaration) {
        function = parent.name?.lexeme ?? 'new';
      }
      if (parent is ClassDeclaration) {
        owner = parent.namePart.typeName.lexeme;
        break;
      }
      if (parent is ExtensionDeclaration) {
        owner = parent.name?.lexeme;
        break;
      }
    }
    return '${owner == null ? '' : '$owner.'}${function ?? '<initializer>'}';
  }

  void _record(
    SimpleIdentifier name,
    AstNode operationNode,
    Expression? receiver, {
    ArgumentList? arguments,
  }) {
    final operation = name.name;
    final element = name.element;
    final uri = element?.library?.uri.toString();
    final externalSave =
        (operation == 'saveFile' && (uri?.contains('file_picker') == true)) ||
        (operation == 'legacyPublicDirectory' &&
            (uri?.contains('app_file_storage') == true));
    if (!externalSave && !_operations.contains(operation)) return;
    final known = element is ExecutableElement;
    final owner = element?.enclosingElement;
    if (_networkSink(receiver?.staticType)) return;
    final io =
        _ioType(receiver?.staticType) ||
        (uri == 'dart:io' &&
            owner is InterfaceElement &&
            const {
              'File',
              'Directory',
              'FileSystemEntity',
              'IOSink',
              'RandomAccessFile',
            }.contains(owner.name));
    if (!io && !externalSave && (known || receiver == null)) return;
    if (const {'open', 'openSync'}.contains(operation) && arguments != null) {
      final modes = arguments.arguments.whereType<NamedExpression>().where(
        (a) => a.name.label.name == 'mode',
      );
      if (modes.isEmpty ||
          modes.single.expression.toSource().endsWith('FileMode.read')) {
        return;
      }
    }
    uses.add(
      FileWriteUse(
        path,
        _symbol(operationNode),
        operation,
        operationNode.toSource(),
        result.lineInfo.getLocation(name.offset).lineNumber,
      ),
    );
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    _record(
      node.methodName,
      node,
      node.realTarget,
      arguments: node.argumentList,
    );
    super.visitMethodInvocation(node);
  }

  @override
  void visitPropertyAccess(PropertyAccess node) {
    if (node.propertyName.element is MethodElement ||
        _unambiguous.contains(node.propertyName.name)) {
      _record(node.propertyName, node, node.realTarget);
    }
    super.visitPropertyAccess(node);
  }

  @override
  void visitPrefixedIdentifier(PrefixedIdentifier node) {
    if (node.identifier.element is MethodElement ||
        _unambiguous.contains(node.identifier.name)) {
      _record(node.identifier, node, node.prefix);
    }
    super.visitPrefixedIdentifier(node);
  }
}

String _sdk(String root) {
  final configuration = File(p.join(root, '.dart_tool/package_config.json'));
  final packages =
      (jsonDecode(configuration.readAsStringSync()) as Map)['packages'] as List;
  final flutter = packages.cast<Map>().singleWhere(
    (row) => row['name'] == 'flutter',
  );
  final directory = configuration.uri
      .resolve(flutter['rootUri'] as String)
      .toFilePath();
  return p.normalize(p.join(directory, '../..', 'bin/cache/dart-sdk'));
}

Future<List<FileWriteUse>> collectFileWrites(
  String root, {
  List<String>? dartPaths,
}) async {
  root = p.normalize(p.absolute(root));
  final uses = <FileWriteUse>[];
  final ownedPackages = Directory(p.join(root, 'packages'))
      .listSync()
      .whereType<Directory>()
      .where((directory) => p.basename(directory.path) != 'app_file_storage')
      .toList();
  final directories = [
    Directory(p.join(root, 'lib')),
    ...ownedPackages
        .map((directory) => Directory(p.join(directory.path, 'lib')))
        .where((directory) => directory.existsSync()),
  ];
  final files =
      dartPaths ??
      [
        for (final directory in directories)
          if (directory.existsSync())
            ...directory
                .listSync(recursive: true)
                .whereType<File>()
                .where((f) => f.path.endsWith('.dart'))
                .map((f) => f.path),
      ];
  final collection = AnalysisContextCollection(
    includedPaths: dartPaths ?? directories.map((d) => d.path).toList(),
    sdkPath: _sdk(root),
  );
  try {
    for (final path in files) {
      final source = File(path).readAsStringSync();
      // Only a speed filter: it cannot grant an exception to a writer.
      if (!_operations.any((name) => source.contains(name)) &&
          !source.contains('saveFile')) {
        continue;
      }
      final result = await collection
          .contextFor(path)
          .currentSession
          .getResolvedUnit(path);
      if (result is! ResolvedUnitResult) {
        throw StateError('Cannot resolve $path');
      }
      final visitor = _DartWrites(p.relative(path, from: root), result);
      result.unit.accept(visitor);
      uses.addAll(visitor.uses);
    }
  } finally {
    await collection.dispose();
  }
  if (dartPaths != null) return uses;
  final native = [
    Directory(p.join(root, 'android/app/src/main')),
    Directory(p.join(root, 'android/app/src/staging')),
    ...ownedPackages
        .map(
          (directory) => Directory(p.join(directory.path, 'android/src/main')),
        )
        .where((directory) => directory.existsSync()),
  ];
  for (final directory in native) {
    for (final file
        in directory
            .listSync(recursive: true)
            .whereType<File>()
            .where((f) => f.path.endsWith('.kt') || f.path.endsWith('.java'))) {
      uses.addAll(
        nativeFileWriteUses(
          file.readAsStringSync(),
          p.relative(file.path, from: root),
        ),
      );
    }
  }
  return uses;
}

List<FileWriteUse> nativeFileWriteUses(String source, String path) {
  final code = source.replaceAllMapped(
    RegExp(
      r"""/\*[\s\S]*?\*/|//[^\n]*|\x22{3}[\s\S]*?\x22{3}|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'""",
    ),
    (m) => m[0]!.replaceAll(RegExp(r'[^\n]'), ' '),
  );
  final pattern = RegExp(
    r'\b(FileOutputStream|FileWriter|OutputStreamWriter|PrintWriter|RandomAccessFile|AtomicFile|openFileOutput|openOutputStream|createTempFile|createTempDirectory|createNewFile|renameTo|mkdirs|mkdir|writeBytes|writeText|appendBytes|appendText|startWrite|finishWrite|failWrite|setLength)\s*\(|\.\s*(write|copyTo|copyRecursively|delete|deleteExisting|deleteIfExists|createFile|createDirectory|createDirectories|copy|writeString|deleteRecursively|outputStream|bufferedWriter|writer|move|newOutputStream|newBufferedWriter)\s*\(',
  );
  final imports = RegExp(
    r'\bimport\s+(?:(?:java\.io|android\.util|java\.nio\.file)\.(FileOutputStream|FileWriter|OutputStreamWriter|PrintWriter|RandomAccessFile|AtomicFile|Files)|kotlin\.io\.(?:path\.)?(writeBytes|writeText|appendBytes|appendText|outputStream|writer|bufferedWriter|copyTo|copyRecursively|moveTo|deleteRecursively|deleteExisting|deleteIfExists|createFile|createDirectory|createDirectories))\b',
  );
  final references = RegExp(
    r'::\s*(writeBytes|writeText|appendBytes|appendText|outputStream|writer|bufferedWriter|copyTo|copyRecursively|deleteRecursively|createNewFile|renameTo|mkdirs|delete|deleteExisting|deleteIfExists|createFile|createDirectory|createDirectories|copy|writeString)\b',
  );
  final uses = <FileWriteUse>[];
  void record(RegExpMatch match, String operation) {
    // Kotlin method declarations do not perform IO; their bodies are scanned.
    if (RegExp(r'\bfun\s+$').hasMatch(code.substring(0, match.start))) {
      return;
    }
    final line = '\n'.allMatches(code.substring(0, match.start)).length + 1;
    final start = code.lastIndexOf('\n', match.start) + 1;
    var end = code.indexOf('\n', match.end);
    if (end < 0) end = code.length;
    uses.add(
      FileWriteUse(
        path,
        _nativeSymbol(code.substring(0, match.start)),
        operation,
        source.substring(start, end).trim(),
        line,
        isMutation: _nativeMutation(code, match, operation, path),
      ),
    );
  }

  for (final match in pattern.allMatches(code)) {
    record(match, match[1] ?? match[2]!);
  }
  for (final match in imports.allMatches(code)) {
    record(match, 'import:${match[1] ?? match[2]!}');
  }
  for (final match in references.allMatches(code)) {
    record(match, 'reference:${match[1]!}');
  }
  return uses;
}

bool _nativeMutation(
  String code,
  RegExpMatch match,
  String operation,
  String path,
) {
  // A fully qualified storage-module delegation is already inside the boundary.
  if (operation == 'copy' &&
      code
          .substring(0, match.start)
          .endsWith('com.fentanest.app_file_storage.PublicFiles')) {
    return false;
  }
  // java.io.File and java.nio.file.Path expose no copy() method: a bare .copy(
  // is always an in-memory data-class/custom copy, never a file copy. The one
  // real file copy with this spelling is java.nio.file.Files.copy, which stays
  // a mutation (pinned by the NIO unit test below).
  if (operation == 'copy') {
    final prefix = code.substring(0, match.start);
    final receiver = RegExp(r'(\w+)\s*$').firstMatch(prefix)?.group(1);
    if (receiver != 'Files' && !prefix.endsWith('java.nio.file.Files')) {
      return false;
    }
    return true;
  }
  // Argument count does not distinguish SQLite.delete from Files.delete(Path).
  // Unknown receivers remain filesystem mutations. Only typed SQLite parameters
  // or the two audited native SQLite owners can opt out.
  if (operation == 'delete') {
    final prefix = code.substring(0, match.start);
    final receiver = RegExp(r'(\w+)\s*$').firstMatch(prefix)?.group(1);
    final methodStart =
        RegExp(r'\bfun\s+\w+\s*\(').allMatches(prefix).lastOrNull?.start ?? 0;
    final scope = prefix.substring(methodStart);
    if (receiver == 'Files' ||
        receiver == 'Path' ||
        prefix.endsWith('java.nio.file.Files')) {
      return true;
    }
    if (receiver != null) {
      final sqliteImported =
          code.contains('import android.database.sqlite.SQLiteDatabase') &&
          !RegExp(
            r'\b(?:class|object|interface)\s+SQLiteDatabase\b',
          ).hasMatch(code);
      final local = RegExp(
        '\\b(?:val|var)\\s+${RegExp.escape(receiver)}\\b[^\\n]*',
      ).allMatches(scope).lastOrNull;
      final typedParameter = RegExp(
        '[,(]\\s*${RegExp.escape(receiver)}\\s*:\\s*(?:android\\.database\\.sqlite\\.)?SQLiteDatabase\\b',
      ).hasMatch(scope.split('{').first);
      if (local == null &&
          typedParameter &&
          (sqliteImported ||
              scope
                  .split('{')
                  .first
                  .contains('android.database.sqlite.SQLiteDatabase'))) {
        return false;
      }
      if (receiver == 'db') {
        if (path ==
                'android/app/src/main/kotlin/com/fentanest/mysafetyreport/ProcessingInboxStore.kt' &&
            code.contains('SQLiteOpenHelper(') &&
            local != null &&
            RegExp(
              r'\bval\s+db\s*=\s*writableDatabase\s*$',
            ).hasMatch(local[0]!)) {
          return false;
        }
        if (path ==
                'packages/community_attestation/android/src/main/kotlin/com/fentanest/community_attestation/CampaignLedger.kt' &&
            sqliteImported &&
            (local == null ||
                RegExp(
                  r'^val\s+db\s*:\s*SQLiteDatabase\s*,?\s*$',
                ).hasMatch(local[0]!)) &&
            RegExp(
              r'internal\s+val\s+db\s*:\s*SQLiteDatabase\b',
            ).hasMatch(prefix) &&
            !RegExp(r'[,(]\s*db\s*:').hasMatch(scope.split('{').first)) {
          return false;
        }
      }
    }
  }
  if (operation == 'write') {
    if (code
        .substring(0, match.start)
        .endsWith('com.fentanest.app_file_storage.PrivateFiles')) {
      return false;
    }
    final prefix = code.substring(0, match.start);
    final receiver = RegExp(r'(\w+)\s*$').firstMatch(prefix)?.group(1);
    if (receiver != null) {
      final methods = RegExp(r'\bfun\s+\w+\s*\(').allMatches(prefix).toList();
      final scope = prefix.substring(methods.isEmpty ? 0 : methods.last.start);
      final declarations = RegExp(
        '\\b(?:val|var)\\s+${RegExp.escape(receiver)}'
        r'\b[^\n]*',
      ).allMatches(scope).toList();
      if (declarations.isNotEmpty &&
          RegExp(
            r'=\s*(?:java\.io\.)?ByteArrayOutputStream\s*\(',
          ).hasMatch(declarations.last[0]!)) {
        return false;
      }
    }
  }
  return true;
}

String _nativeSymbol(String prefix) {
  final owners = RegExp(
    r'\b(?:class|object)\s+(\w+)',
  ).allMatches(prefix).toList();
  final methods = RegExp(
    r'\bfun\s+(\w+)\s*\(|\b(?:public|private|protected)\s+(?:static\s+)?[\w<>?]+\s+(\w+)\s*\(',
  ).allMatches(prefix).toList();
  final owner = owners.isEmpty ? '<top-level>' : owners.last[1]!;
  final method = methods.isEmpty
      ? '<initializer>'
      : (methods.last[1] ?? methods.last[2])!;
  return '$owner.$method';
}

List<String> checkAllowList(
  List<FileWriteUse> uses,
  List<Map<String, dynamic>> entries,
) {
  final errors = <String>[];
  final remaining = <String, int>{};
  for (final entry in entries) {
    if (!const ['B', 'C'].contains(entry['stage']) ||
        (entry['reason'] as String? ?? '').isEmpty ||
        (entry['symbol'] as String? ?? '').isEmpty ||
        (entry['path'] as String? ?? '').contains('*')) {
      errors.add('Invalid temporary exception: $entry');
    }
    final key =
        '${entry['path']}|${entry['symbol']}|${entry['operation']}|${entry['sha256']}';
    if (remaining.containsKey(key)) errors.add('Duplicate exception: $key');
    remaining[key] = entry['count'] as int;
  }
  for (final use in uses) {
    final count = remaining[use.key] ?? 0;
    if (count <= 0 && !use.isMutation) continue;
    if (count <= 0) {
      errors.add('Direct file mutation outside app_file_storage: $use');
    } else {
      remaining[use.key] = count - 1;
    }
  }
  for (final entry in remaining.entries.where((e) => e.value > 0)) {
    errors.add('Stale exception (remove it): ${entry.key}');
  }
  return errors;
}

Future<void> main(List<String> args) async {
  final root = Directory.current.path;
  final uses = await collectFileWrites(root);
  if (args.contains('--inventory')) {
    stdout.writeln(
      const JsonEncoder.withIndent(
        '  ',
      ).convert(uses.map((u) => u.toJson()).toList()),
    );
    return;
  }
  final entries =
      (jsonDecode(
                File(
                  'tool/file_storage/temporary_writers.json',
                ).readAsStringSync(),
              )
              as List)
          .cast<Map<String, dynamic>>();
  final errors = [
    if (entries.isNotEmpty) 'C5 boundary forbids new temporary allowances.',
    ...checkAllowList(uses, entries),
  ];
  if (errors.isNotEmpty) {
    stderr.writeln(errors.join('\n'));
    exitCode = 1;
  } else {
    stdout.writeln(
      'File write boundary passed; ${entries.length} exact staged allowances, ${entries.where((e) => e['stage'] == 'B').length} phase B.',
    );
  }
}
