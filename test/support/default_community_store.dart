// OWNER (optlink-4.9 CREATION-SCOPE): a NEW community store needs its original
// creation record under a confirmed root. A host test has no platform root
// (CreationScopeRoots → rootUnavailable/unsupportedHost), so product code that
// opens the default store (`CommunityStore.open()`) cannot create it there.
// This creates the default store once with an explicit test root and closes it:
// The state of a phone after its first start. The product's later default open
// reopens the existing file, which needs no creation root. Call it after
// `databaseFactory.setDatabasesPath(dir)`.
import 'package:path/path.dart' as p;
import 'package:safetyreport/community/community_store.dart';
import 'package:sqflite/sqflite.dart' show getDatabasesPath;

Future<void> prepareDefaultCommunityStore() async {
  final dir = await getDatabasesPath();
  final path = p.join(dir, communityStoreFileName);
  await CommunityStore.open(
    path: path,
    scopeRoot: p.join(dir, 'creation-scope'),
  );
  await CommunityStore.closeForTest(path);
}
