import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/ios_file_transfer.dart';

// Presentation evidence only. Does not claim a provider save/import completed.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('request system file sheet for host visual inspection', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: Center(child: Text('파일 내보내기 시험'))),
      ),
    );
    await tester.pumpAndSettle();
    const mode = String.fromEnvironment('S5_SHEET', defaultValue: 'share');
    if (mode == 'picker') {
      unawaited(IosFileTransfer.pickDatabaseFiles());
    } else {
      final root = await getTemporaryDirectory();
      final file = File('${root.path}/s5-share-proof.txt');
      await PrivateFiles.writeText(file, '한글\n파일 내보내기 시험');
      // Kept in OS temporary space while the external sheet is presenting.
      unawaited(IosFileTransfer.share([file.path]));
    }
    await Future<void>.delayed(Duration(seconds: mode == 'picker' ? 15 : 3));
    debugPrint('S5_SHEET_READY $mode');
    await Future<void>.delayed(const Duration(seconds: 12));
    expect(IosFileTransfer.anchor()!.size.isEmpty, isFalse);
  });
}
