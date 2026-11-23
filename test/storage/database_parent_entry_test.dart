// OWNER 12th review P1 (release blocking): on a new Android install the community open created the databases
// directory through PrivateFiles.ensureDirectory, which native refuses (not a private root), so the first open
// failed. The DB-parent entry (DatabaseStorage.ensureDatabaseParent → native dbEnsureDatabaseParent) creates
// only that directory. The Android branch is chosen by the injectable storage platform (debugNativeBridge), not
// a direct Platform.isAndroid test — the blind spot that hid this from host tests.
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/creation_scope_record.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const privateChannel = MethodChannel('com.fentanest.app_file_storage/files');
  late Directory root;
  late List<String> calls;
  late Object? Function(String parent) parentAnswer;
  setUpAll(sqfliteFfiInit);
  setUp(() async {
    root = await Directory.systemTemp.createTemp('db-parent-');
    calls = [];
    DatabaseStorage.debugNativeBridge = true;
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(DatabaseStorage.channel, (c) async {
      calls.add(c.method);
      switch (c.method) {
        case 'dbResolve':
          return {'path': (c.arguments as Map)['path'] as String, 'family': ''};
        case 'transferCommunityOpenAllowed':
          return true;
        case 'dbEnsureDatabaseParent':
          return parentAnswer((c.arguments as Map)['path'] as String);
        default:
          throw PlatformException(code: 'UNEXPECTED_${c.method}');
      }
    });
    if (DatabaseStorage.channel.name != privateChannel.name) {
      messenger.setMockMethodCallHandler(privateChannel, (c) async {
        calls.add('private:${c.method}');
        throw PlatformException(code: 'FILE_STORAGE');
      });
    }
  });
  tearDown(() async {
    DatabaseStorage.debugNativeBridge = false;
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(DatabaseStorage.channel, null);
    messenger.setMockMethodCallHandler(privateChannel, null);
    await root.delete(recursive: true);
  });

  test('new install: the open asks the DB-parent entry for exactly the parent and opens', () async {
    final parent = '${root.path}/databases';
    final path = '$parent/community.db';
    final asked = <String>[];
    parentAnswer = (requested) {
      asked.add(requested);
      Directory(requested).createSync(recursive: true); // what native does for the DB root
      return true;
    };
    final store = await CommunityStore.open(
      path: path,
      factory: databaseFactoryFfi,
      scopeRoot: '${root.path}/scope',
    );
    addTearDown(() => CommunityStore.closeForTest(path));
    expect(asked, [parent]);
    expect(calls.where((m) => m.startsWith('private:')), isEmpty,
        reason: 'the private-directory entry (native refusal) is not used for the DB parent');
    expect(File(path).existsSync(), isTrue);
    expect(store.path, path);
  });

  test('native refusal: typed open failure, no database file and no creation record', () async {
    final parent = '${root.path}/databases';
    final path = '$parent/community.db';
    parentAnswer = (_) => throw PlatformException(code: 'FILE_STORAGE');
    await expectLater(
      CommunityStore.open(path: path, factory: databaseFactoryFfi, scopeRoot: '${root.path}/scope'),
      throwsA(isA<CreationScopeException>().having(
        (e) => e.code, 'code', CreationScopeFailure.rootUnavailable)),
    );
    expect(File(path).existsSync(), isFalse);
    final scope = Directory('${root.path}/scope');
    expect(scope.existsSync() ? scope.listSync(recursive: true) : const [], isEmpty);
  });
}
