import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/sharing_restart_request.dart';

void main() {
  final fixture =
      jsonDecode(
            File(
              'packages/app_file_storage/test/fixtures/sharing_restart_request_v2.json',
            ).readAsStringSync(),
          )
          as Map;
  for (final row in (fixture['cases'] as List).cast<Map>()) {
    test(row['name'] as String, () async {
      final temp = await Directory.systemTemp.createTemp('history-restart-v2');
      addTearDown(() => temp.delete(recursive: true));
      final store = SharingRestartRequestStore(noBackupRoot: temp.path);
      final file = await store.file();
      await file.parent.create();
      await file.writeAsString(row['text'] as String);
      final result = await store.read();
      if (row['state'] == null) {
        expect(result, isA<RestartRequestUnreadable>());
      } else {
        final record = (result as RestartRequestPresent).record;
        expect(record.state.wire, row['state']);
        expect(record.isSharedHistory, isTrue);
        expect(record.toWire(), jsonDecode(row['text'] as String));
      }
    });
  }
}
