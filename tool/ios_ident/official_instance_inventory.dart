// ignore_for_file: depend_on_referenced_packages, avoid_print
import 'dart:convert';
import 'dart:io';
import 'package:analyzer/dart/analysis/analysis_context_collection.dart';
import 'package:analyzer/dart/analysis/results.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/dart/element/type.dart';
import 'package:crypto/crypto.dart';

const ownedTypes = {
  'OfficialIosClient',
  'OfficialPortalAuthTransport',
  'Client',
  'BaseClient',
  'IosOfficialPortalAuthTransport',
  'IosVideoDownload',
};

class Calls extends RecursiveAstVisitor<void> {
  Calls(this.file, this.lines);
  final String file;
  final dynamic lines;
  @override
  void visitMethodInvocation(MethodInvocation node) {
    final type = node.realTarget?.staticType;
    if (type is InterfaceType &&
        [
          type,
          ...type.allSupertypes,
        ].any((t) => ownedTypes.contains(t.element.name))) {
      AstNode? p = node.parent;
      var use = 'nested';
      if (p is AwaitExpression) use = 'await';
      if (p is ExpressionStatement) use = 'discard';
      if (p is ReturnStatement || p is ExpressionFunctionBody) use = 'return';
      if (p is VariableDeclaration || p is AssignmentExpression) use = 'store';
      String owner = '';
      for (AstNode? a = node.parent; a != null; a = a.parent) {
        if (a is MethodDeclaration) {
          owner = a.name.lexeme;
          break;
        }
        if (a is FunctionDeclaration) {
          owner = a.name.lexeme;
          break;
        }
      }
      print(
        jsonEncode({
          'file': file,
          'line': lines.getLocation(node.offset).lineNumber,
          'type': type.getDisplayString(),
          'method': node.methodName.name,
          'result': node.staticType?.getDisplayString(),
          'owner': owner,
          'use': use,
          'source': node.toSource(),
          'hash': sha256
              .convert(utf8.encode(node.toSource()))
              .toString()
              .substring(0, 12),
        }),
      );
    }
    super.visitMethodInvocation(node);
  }
}

Future<void> main() async {
  final root = Directory.current.absolute.path;
  final collection = AnalysisContextCollection(includedPaths: ['$root/lib']);
  final files =
      Directory('lib')
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.dart'))
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));
  for (final f in files) {
    final path = f.absolute.path;
    final result = await collection
        .contextFor(path)
        .currentSession
        .getResolvedUnit(path);
    if (result is! ResolvedUnitResult) {
      throw StateError('cannot resolve ${f.path}: $result');
    }
    result.unit.accept(Calls(f.path, result.lineInfo));
  }
}
