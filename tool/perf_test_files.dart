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
    hasPerf =
        _literalTags(expression, path).toSet().contains('perf') || hasPerf;
  }
}

Iterable<String> _literalTags(Expression? expression, String path) sync* {
  final Iterable<AstNode?> tags = switch (expression) {
    ListLiteral(:final elements) => elements,
    SetOrMapLiteral(:final elements) => elements,
    _ => [expression],
  };
  for (final tag in tags) {
    if (tag is NullLiteral) continue;
    if (tag is! StringLiteral || tag.stringValue == null) {
      throw FormatException(
        'Cannot determine test tags in $path. Use literal tags.',
      );
    }
    yield tag.stringValue!;
  }
}

/// The pinned test runner reads suite metadata on the first directive before
/// deciding whether to load a suite. A test-level tag is applied after loading.
Iterable<String> expectedLoadedSuites(
  Iterable<String> paths,
  Set<String> excludedTags,
) sync* {
  for (final path in paths) {
    final unit = parseString(
      content: File(path).readAsStringSync(),
      path: path,
    ).unit;
    final annotations = unit.directives.firstOrNull?.metadata ?? [];
    final tags = annotations
        .where((node) => node.name.name.split('.').last == 'Tags')
        .expand((node) => _literalTags(node.arguments?.arguments.single, path));
    if (!tags.any(excludedTags.contains)) yield path;
  }
}

void main(List<String> args) {
  final List<String> paths;
  if (args.isEmpty) {
    paths = discoverPerfTests(Directory('test'));
  } else if (args.length >= 3 && args.first == 'expected-loaded') {
    final assigned = File(args[1]).readAsStringSync().split('\x00');
    paths = expectedLoadedSuites(
      assigned.where((path) => path.isNotEmpty),
      args.skip(2).toSet(),
    ).toList();
  } else {
    stderr.writeln(
      'Usage: perf_test_files.dart [expected-loaded <suite-list> <excluded-tags>...]',
    );
    exitCode = 2;
    return;
  }
  if (paths.isEmpty) {
    stderr.writeln('No Flutter tests selected.');
    exitCode = 1;
    return;
  }
  stdout.write('${paths.join('\x00')}\x00');
}
