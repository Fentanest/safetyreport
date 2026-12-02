import 'dart:io';

import 'package:app_file_storage/app_file_storage.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('D251 OWNER and Dart accept the same exact argument keys', () {
    final source = File(
      'packages/app_file_storage/android/src/main/kotlin/com/fentanest/app_file_storage/TransferQuarantine.kt',
    ).readAsStringSync();
    final block = RegExp(
      r'val sharedHistoryArgumentKeys: Map<String, Set<String>> = mapOf\(([\s\S]*?)\n    \)',
    ).firstMatch(source)!.group(1)!;
    final native = {
      for (final entry in RegExp(
        r'"(\w+)" to (?:setOf\(([^)]*)\)|emptySet\(\))',
      ).allMatches(block))
        entry.group(1)!: {
          for (final key in RegExp(r'"(\w+)"').allMatches(entry.group(2) ?? ''))
            key.group(1)!,
        },
    };
    expect(native, hasLength(7));
    expect(native, TransferChannel.sharedHistoryArgumentKeys);
  });
}
