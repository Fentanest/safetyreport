// optlink-4.9.1 F6 same-session gap: while the transferred-in shared family is not fully quarantined, NO path opens
// the community store — the screen path included (it enters through CommunityStore.open → openAppDatabase →
// DatabaseStorage.open, the one entry every community open uses). Native bridge branch against a mocked channel.
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late List<String> calls;
  late bool allowed;
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() async {
    root = await Directory.systemTemp.createTemp('transfer-fence-');
    calls = [];
    DatabaseStorage.debugNativeBridge = true;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(DatabaseStorage.channel, (c) async {
          calls.add(c.method);
          switch (c.method) {
            case 'dbResolve':
              final path = (c.arguments as Map)['path'] as String;
              return {'path': path, 'family': ''};
            case 'transferCommunityOpenAllowed':
              return allowed;
            default:
              // Past the fence: the open goes on (any further native step is outside this test).
              throw PlatformException(code: 'PAST_FENCE');
          }
        });
  });
  tearDown(() async {
    DatabaseStorage.debugNativeBridge = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(DatabaseStorage.channel, null);
    await root.delete(recursive: true);
  });

  test(
    'quarantine unfinished: the community store open is refused with a typed error, no file is created',
    () async {
      allowed = false;
      final path = '${root.path}/community.db';
      await expectLater(
        CommunityStore.open(path: path),
        throwsA(isA<TransferQuarantinePending>()),
      );
      expect(calls, contains('transferCommunityOpenAllowed'));
      expect(
        File(path).existsSync(),
        isFalse,
        reason: 'no second genesis while the quarantine is unfinished',
      );
    },
  );

  test(
    'quarantine unfinished: no creation record is written before the fence refuses',
    () async {
      // OWNER's CreationScope.ensureForOpen writes the original creation record for a new file. The record
      // family is F6 transfer evidence (OwnerTransferReader.creationRecordFamily), so it must not be created
      // while the quarantine is unfinished: the fence comes before any write of the community family.
      allowed = false;
      final path = '${root.path}/community.db';
      final scopeRoot = Directory('${root.path}/scope');
      await expectLater(
        CommunityStore.open(path: path, scopeRoot: scopeRoot.path),
        throwsA(isA<TransferQuarantinePending>()),
      );
      expect(calls.first, 'dbResolve');
      expect(calls, contains('transferCommunityOpenAllowed'));
      expect(
        scopeRoot.existsSync() ? scopeRoot.listSync(recursive: true) : const [],
        isEmpty,
        reason: 'no creation record family while the quarantine is unfinished',
      );
      expect(File(path).existsSync(), isFalse);
    },
  );

  test('quarantine finished: the open passes the fence', () async {
    allowed = true;
    final path = '${root.path}/community.db';
    Object? error;
    try {
      await CommunityStore.open(path: path);
    } catch (e) {
      error = e;
    }
    expect(error, isNot(isA<TransferQuarantinePending>()));
    expect(calls, contains('transferCommunityOpenAllowed'));
  });

  test('other stores are never asked (personal use is untouched)', () async {
    allowed = false;
    try {
      await DatabaseStorage.open(
        databaseFactory,
        '${root.path}/standalone_reports.db',
      );
    } catch (_) {}
    expect(calls, isNot(contains('transferCommunityOpenAllowed')));
  });
}
