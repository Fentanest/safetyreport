// D274 O4 parity: the OWNER confirmation-record read (Kotlin RestartRequest, TransferQuarantine.restartRequestPending)
// and the Dart read (SharingRestartRequestStore) are bound by one shared fixture. Each case's exact file content is
// written as request.json and read by the product reader: `record` valid → present with that `state`, invalid →
// unreadable (never absent). The fixture is OWNER's; it is not edited here.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/sharing_restart_request.dart';

/// Cases where the Dart reader today answers differently from the fixture — reported to 총괄 (`[D274-R2-O4-PARITY]`),
/// NOT resolved here (the fixture is OWNER's and neither side is chosen). Each entry pins the Dart answer, so a
/// change on either side makes this test fail and forces the decision to be applied on both. Remove an entry when
/// the fixture and the Dart reader agree again.
const _divergent = <String, ({String dart, String why})>{
  // R2 bbb18de6 made formatVersion a strict int (1.0 was accepted by 517f9e80, the fixture's source).
  'format_version_1_0_equals_1_in_dart': (
    dart: 'invalid',
    why: 'R2 bbb18de6: formatVersion must be the int 1',
  ),
  'format_version_1e0': (
    dart: 'invalid',
    why: 'R2 bbb18de6: formatVersion must be the int 1',
  ),
};

void main() {
  final fixture =
      jsonDecode(
            File(
              'packages/app_file_storage/test/fixtures/sharing_restart_request_v1.json',
            ).readAsStringSync(),
          )
          as Map<String, Object?>;
  late Directory root;
  setUp(() => root = Directory.systemTemp.createTempSync('restart_parity'));
  tearDown(() => root.deleteSync(recursive: true));

  File requestFile() => File('${root.path}/sharing-restart/request.json');

  for (final c in (fixture['cases'] as List).cast<Map<String, Object?>>()) {
    test('${c['name']}: ${c['record']}', () async {
      final f = requestFile()..parent.createSync(recursive: true);
      if (c['text'] case final String text) {
        f.writeAsStringSync(text);
      } else {
        f.writeAsBytesSync(base64Decode(c['bytesBase64']! as String));
      }
      final read = await SharingRestartRequestStore(
        noBackupRoot: root.path,
      ).read();
      final divergent = _divergent[c['name']];
      if (divergent != null) {
        expect(divergent.dart, isNot(c['record']), reason: 'still divergent');
        expect(
          read is RestartRequestPresent ? 'valid' : 'invalid',
          divergent.dart,
          reason: divergent.why,
        );
        return;
      }
      if (c['record'] == 'valid') {
        expect(read, isA<RestartRequestPresent>());
        expect((read as RestartRequestPresent).record.state.wire, c['state']);
      } else {
        expect(read, isA<RestartRequestUnreadable>());
      }
    });
  }

  group(
    'bytes: a leading BOM and non-UTF-8 are format violations (총괄 결정 PARITY-2)',
    () {
      const valid =
          '{"formatVersion":1,"restartId":"0f8fad5b-d9cb-469f-a165-70867728950e","state":"requested",'
          '"eligibility":"control_row_unreadable","sourceReason":null,"requestedAtSec":1,'
          '"quarantineId":null,"outcome":null,"failedStarts":0}';

      Future<SharingRestartRequestRead> readBytes(List<int> bytes) async {
        requestFile()
          ..parent.createSync(recursive: true)
          ..writeAsBytesSync(bytes);
        return SharingRestartRequestStore(noBackupRoot: root.path).read();
      }

      test(
        'a valid record with a leading BOM is malformed (the decoder would drop it silently)',
        () async {
          final r = await readBytes([0xEF, 0xBB, 0xBF, ...utf8.encode(valid)]);
          expect((r as RestartRequestUnreadable).reason, 'request_malformed');
          // The same bytes without the BOM are present.
          expect(
            await readBytes(utf8.encode(valid)),
            isA<RestartRequestPresent>(),
          );
        },
      );

      test('bytes that are not UTF-8 are malformed', () async {
        final bytes = utf8.encode(valid);
        bytes[5] = 0xFF;
        final r = await readBytes(bytes);
        expect((r as RestartRequestUnreadable).reason, 'request_malformed');
      });
    },
  );

  group('links are read failures (OWNER parity)', () {
    const valid =
        '{"formatVersion":1,"restartId":"0f8fad5b-d9cb-469f-a165-70867728950e","state":"requested",'
        '"eligibility":"control_row_unreadable","sourceReason":null,"requestedAtSec":1,'
        '"quarantineId":null,"outcome":null,"failedStarts":0}';

    test(
      'a link to a valid record in the request.json place → unreadable',
      () async {
        final real = File('${root.path}/elsewhere.json')
          ..writeAsStringSync(valid);
        Directory('${root.path}/sharing-restart').createSync();
        Link(requestFile().path).createSync(real.path);
        expect(
          await SharingRestartRequestStore(noBackupRoot: root.path).read(),
          isA<RestartRequestUnreadable>(),
        );
        // The same record as a plain file is present (the link is the only difference).
        Link(requestFile().path).deleteSync();
        requestFile().writeAsStringSync(valid);
        expect(
          await SharingRestartRequestStore(noBackupRoot: root.path).read(),
          isA<RestartRequestPresent>(),
        );
      },
    );

    test('a link in the folder place → unreadable', () async {
      final realDir = Directory('${root.path}/real')..createSync();
      File('${realDir.path}/request.json').writeAsStringSync(valid);
      Link('${root.path}/sharing-restart').createSync(realDir.path);
      expect(
        await SharingRestartRequestStore(noBackupRoot: root.path).read(),
        isA<RestartRequestUnreadable>(),
      );
    });
  });
}
