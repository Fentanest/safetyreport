import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/creation_scope_record.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Invoked by the vertical host test in a separate Flutter process.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a cold store open leaves guarded publication to the gateway', () async {
    final database = Platform.environment['SR_LEGACY_PUBLICATION_DATABASE']!;
    final scope = Platform.environment['SR_LEGACY_PUBLICATION_SCOPE']!;
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await CommunityStore.open(path: database, scopeRoot: scope);
    await CommunityStore.closeForTest(database);
    final file = await CreationScopeRecord.fileFor(database, scopeRoot: scope);
    final phase = CreationScopeRecord.decode(await file.readAsString())?['phase'];
    expect(phase, 'PREPARED');
  });
}
