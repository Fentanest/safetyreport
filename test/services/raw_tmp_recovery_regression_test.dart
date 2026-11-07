import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/raw_detail.dart';

void main() {
  for (final previous in <String?>[null, '{broken', '[]', '{}']) {
    test(
      'interrupted raw copy survives unless final JSON object is valid: $previous',
      () async {
        final directory = await Directory.systemTemp.createTemp(
          'raw-tmp-regression-',
        );
        try {
          final target = File('${directory.path}/report.json');
          final temporary = File('${target.path}.tmp');
          if (previous != null) await target.writeAsString(previous);
          const recovery = '{"result":{"value":"possible recovery"}}';
          await temporary.writeAsString(recovery);
          await writeRawDetailFile('report', {
            'result': {'value': 'fresh'},
          }, dir: directory);
          if (previous == '{}') {
            expect(await temporary.exists(), isFalse);
          } else {
            expect(
              await temporary.exists(),
              isTrue,
              reason:
                  'An interrupted copy must not be overwritten or deleted without a valid final object',
            );
            expect(await temporary.readAsString(), recovery);
          }
        } finally {
          await directory.delete(recursive: true);
        }
      },
    );
  }
}
