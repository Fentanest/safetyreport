import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/db_export_diagnostics.dart';

void main() {
  test(
    'storage-full cause is safe and the same exception reaches the caller',
    () async {
      final lines = <String>[];
      final originalPrint = debugPrint;
      debugPrint = (message, {wrapWidth}) {
        if (message != null) lines.add(message);
      };
      addTearDown(() => debugPrint = originalPrint);
      const error = FileSystemException(
        'secret-message',
        '/private/canary',
        OSError('secret-os', 28),
      );
      await expectLater(
        DbExportDiagnostics.run<void>(
          DbExportStep.temporaryFile,
          () async => throw error,
        ),
        throwsA(same(error)),
      );
      expect(lines, [
        'SR_DB_EXPORT failed step=temporaryFile code=storage_full',
      ]);
    },
  );

  test('a failed diagnostic sink cannot replace a storage failure', () async {
    final originalPrint = debugPrint;
    debugPrint = (message, {wrapWidth}) => throw StateError('sink unavailable');
    addTearDown(() => debugPrint = originalPrint);
    const error = FormatException('private target');
    await expectLater(
      DbExportDiagnostics.run<void>(
        DbExportStep.sharingRecords,
        () async => throw error,
      ),
      throwsA(same(error)),
    );
    expect(
      await DbExportDiagnostics.run(
        DbExportStep.personalBackup,
        () async => 42,
      ),
      42,
    );
  });
}
