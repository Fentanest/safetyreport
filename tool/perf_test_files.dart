import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';

/// Use the same entry points as Flutter's default test discovery. Tags in
/// comments and sample Dart source strings do not select a suite.
List<String> discoverPerfTests(Directory testDirectory) {
  final paths = <String>[];
  for (final entry in testDirectory.listSync(
    recursive: true,
    followLinks: false,
  )) {
    if (!entry.path.endsWith('_test.dart') ||
        !FileSystemEntity.isFileSync(entry.path)) {
      continue;
    }
    final tree = parseString(
      content: File(entry.path).readAsStringSync(),
      path: entry.path,
    );
    final tags = _PerfTags(entry.path);
    tree.unit.accept(tags);
    if (tags.hasPerf) paths.add(entry.path);
  }
  return paths..sort();
}

class _PerfTags extends RecursiveAstVisitor<void> {
  _PerfTags(this.path);

  final String path;
  bool hasPerf = false;

  @override
  void visitAnnotation(Annotation node) {
    if (node.name.name.split('.').last == 'Tags') {
      final arguments = node.arguments?.arguments;
      _readTags(arguments?.single);
    }
    super.visitAnnotation(node);
  }

  @override
  void visitNamedExpression(NamedExpression node) {
    if (node.name.label.name == 'tags') _readTags(node.expression);
    super.visitNamedExpression(node);
  }

  void _readTags(Expression? expression) {
    final Iterable<AstNode?> tags = switch (expression) {
      ListLiteral(:final elements) => elements,
      SetOrMapLiteral(:final elements) => elements,
      _ => [expression],
    };
    for (final tag in tags) {
      if (tag is NullLiteral) continue;
      if (tag is! StringLiteral || tag.stringValue == null) {
        // A computed tag could select a test excluded by the main suite.
        throw FormatException(
          'Cannot determine test tags in $path. Use literal tags.',
        );
      }
      if (tag.stringValue == 'perf') hasPerf = true;
    }
  }
}

void main() {
  final paths = discoverPerfTests(Directory('test'));
  if (paths.isEmpty) {
    stderr.writeln('No perf-tagged Flutter tests found under test/.');
    exitCode = 1;
    return;
  }
  stdout.write('${paths.join('\x00')}\x00');
}
