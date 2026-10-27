import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/v3/canonical.dart';

void main() {
  const root = 'contracts/community-ingest-v3';
  test('v3 immutable copy matches manifest', () {
    expect(
      File('lib/community/v3/canonical.dart').readAsBytesSync(),
      File('$root/runtime/canonical.dart').readAsBytesSync(),
    );
    final names = <String>{'MANIFEST.sha256'};
    for (final line in File('$root/MANIFEST.sha256').readAsLinesSync()) {
      final split = line.indexOf('  ');
      final name = line.substring(split + 2).replaceFirst(RegExp(r'^\./'), '');
      names.add(name);
      expect(
        sha256.convert(File('$root/$name').readAsBytesSync()).toString(),
        line.substring(0, split),
        reason: name,
      );
    }
    expect(
      Directory(root)
          .listSync(recursive: true)
          .whereType<File>()
          .map((f) => f.path.substring(root.length + 1))
          .toSet(),
      names,
    );
  });
  for (final file in ['canonical', 'composed']) {
    for (final row
        in jsonDecode(File('$root/vectors/$file.json').readAsStringSync())
            as List) {
      test('v3 $file ${row['name']} canonical/signature bytes', () {
        final bytes = row['kind'] == 'signature'
            ? signingBytes(
                row['method'],
                row['route'],
                (row['envelope'] as Map).cast<String, Object?>(),
              )
            : utf8.encode(canonicalV3(row['value']));
        expect(utf8.decode(bytes), row['canonical']);
        expect(
          bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join(),
          row['utf8_hex'],
        );
        expect(sha256.convert(bytes).toString(), row['sha256']);
      });
    }
  }
  test('signed metadata cannot change without changing digest', () {
    final row =
        (jsonDecode(File('$root/vectors/composed.json').readAsStringSync())
                    as List)
                .first
            as Map;
    final envelope = (jsonDecode(jsonEncode(row['envelope'])) as Map)
        .cast<String, Object?>();
    final before = signingBytes(row['method'], row['route'], envelope);
    envelope['run_id'] = '11111111-1111-4111-8111-111111111111';
    expect(signingBytes(row['method'], row['route'], envelope), isNot(before));
  });
}
