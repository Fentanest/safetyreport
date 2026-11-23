// UploadPause.read: a broken stored value is "no pause" (documented intent:
// never block uploads forever on a corrupt record), but a failed DB READ is
// not a value at all. Sending must stay closed while the pause cannot be
// read, with a diagnostic, and the banner must not claim a server pause.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/upload_pause.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();
  late Directory tmp;
  late String path;
  late CommunityStore store;
  final diags = <Map>[];
  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('upload_pause_read');
    path = '${tmp.path}/community.db';
    store = await CommunityStore.open(scopeRoot: '$path.scope', path: path, factory: databaseFactoryFfi);
    UploadPause.current.value = null;
    diags.clear();
    RuntimeDiagnostics.sink = (line) =>
        diags.add(jsonDecode(line.substring('SR_U2 '.length)) as Map);
  });
  tearDown(() async {
    RuntimeDiagnostics.sink = null;
    UploadPause.current.value = null;
    try {
      await CommunityStore.closeForTest(path);
    } catch (_) {}
    await tmp.delete(recursive: true);
  });

  test('a stored pause is read and published', () async {
    await store.setMeta(
      UploadPause.metaKey,
      jsonEncode({'paused': true, 'source': 'status', 'saved_at': 1}),
    );
    final pause = await UploadPause.read(store);
    expect(pause?.paused, isTrue);
    expect(pause?.source, 'status');
    expect(await UploadPause.isPaused(store), isTrue);
    expect(UploadPause.current.value?.source, 'status');
  });

  test('a broken stored value is no pause, and it is diagnosed', () async {
    await store.setMeta(UploadPause.metaKey, '{not json');
    expect(await UploadPause.read(store), isNull);
    expect(await UploadPause.isPaused(store), isFalse);
    expect(
      diags.where((d) => d['code'] == 'upload_pause_malformed'),
      isNotEmpty,
    );
  });

  test(
    'a failed DB read keeps sending closed and never shows a server pause',
    () async {
      // A real earlier reading with operator text; an unreadable result has
      // none, so publishing it would replace this banner.
      const shown = UploadPause(
        paused: true,
        source: 'status',
        savedAt: 1,
        message: '서버 점검 중이에요.',
      );
      UploadPause.current.value = shown;
      await CommunityStore.closeForTest(path); // real read failure from now on
      final pause = await UploadPause.read(store);
      expect(pause, isNotNull, reason: 'unreadable is not "no pause"');
      expect(pause!.paused, isTrue);
      expect(pause.source, 'unreadable');
      expect(await UploadPause.isPaused(store), isTrue);
      expect(
        diags.where((d) => d['code'] == 'upload_pause_unreadable'),
        isNotEmpty,
      );
      expect(
        identical(UploadPause.current.value, shown),
        isTrue,
        reason: 'the banner keeps the last real reading',
      );
    },
  );
}
