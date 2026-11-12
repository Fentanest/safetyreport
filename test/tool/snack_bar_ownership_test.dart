import 'dart:io';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('only the common notice module owns ScaffoldMessenger snack operations', () {
    final calls = RegExp(r'\.\s*(showSnackBar|hideCurrentSnackBar|removeCurrentSnackBar|clearSnackBars)\s*\(');
    final violations = <String>[];
    for (final file in Directory('lib').listSync(recursive: true).whereType<File>()) {
      if (!file.path.endsWith('.dart') || file.path == 'lib/widgets/sr_snack_bar.dart') continue;
      if (calls.hasMatch(file.readAsStringSync())) violations.add(file.path);
    }
    expect(violations, isEmpty);
  });
}
