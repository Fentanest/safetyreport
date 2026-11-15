// M1b R2 P2-B: W4 단일 원천에서 목적/generation별 identity 보존.
// normal lane과 campaign G1/G2가 run_identity 행 하나를 공유하지 않는다.
// campaign 패키지에 별도 ID 저장소를 두지 않는다.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/v3/run_identity.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late CommunityStore store;

  Map<String, Object?> ctx(Object? gen) => {
        'contributor_fingerprint': 'fp1',
        'connection_id': 'c1',
        'writer_epoch': 7,
        'dataset_key': 'ds',
        'consent_grant_id': 'g1',
        'campaign_generation': gen,
      };

  setUp(() async {
    sqfliteFfiInit();
    SharedPreferences.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('v3-gen-id-');
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/c.db'}.scope', 
        path: '${dir.path}/c.db', factory: databaseFactoryFfi);
    await store.setMeta('local_dataset_id', 'local-1');
  });

  tearDown(() async {
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });

  test('normal→G1→normal→G1에서 같은 key는 같은 id를 유지한다', () async {
    final normal1 = await resolveUploadRunId(
        store: store, context: ctx(null), owner: 'owner');
    final g1a = await resolveUploadRunId(
        store: store, context: ctx(1), owner: 'owner');
    expect(g1a, isNot(normal1));
    final normal2 = await resolveUploadRunId(
        store: store, context: ctx(null), owner: 'owner');
    expect(normal2, normal1);
    final g1b = await resolveUploadRunId(
        store: store, context: ctx(1), owner: 'owner');
    expect(g1b, g1a);
  });

  test('G1/G2 교차해도 서로를 덮지 않는다', () async {
    final g1 = await resolveUploadRunId(
        store: store, context: ctx(1), owner: 'owner');
    final g2 = await resolveUploadRunId(
        store: store, context: ctx(2), owner: 'owner');
    expect(g2, isNot(g1));
    expect(
        await resolveUploadRunId(
            store: store, context: ctx(1), owner: 'owner'),
        g1);
    expect(
        await resolveUploadRunId(
            store: store, context: ctx(2), owner: 'owner'),
        g2);
  });

  test('reopen 뒤에도 lane별 id가 유지된다', () async {
    final normal = await resolveUploadRunId(
        store: store, context: ctx(null), owner: 'owner');
    final g1 = await resolveUploadRunId(
        store: store, context: ctx(1), owner: 'owner');
    final path = store.path;
    await CommunityStore.closeForTest(path);
    store = await CommunityStore.open(scopeRoot: '$path.scope', 
        path: path, factory: databaseFactoryFfi);
    expect(
        await resolveUploadRunId(
            store: store, context: ctx(null), owner: 'owner'),
        normal);
    expect(
        await resolveUploadRunId(
            store: store, context: ctx(1), owner: 'owner'),
        g1);
  });

  test('동시 최초 resolve도 generation별로 하나의 id에 수렴한다', () async {
    final ids = await Future.wait([
      resolveUploadRunId(store: store, context: ctx(1), owner: 'owner'),
      resolveUploadRunId(store: store, context: ctx(1), owner: 'owner'),
      resolveUploadRunId(store: store, context: ctx(null), owner: 'owner'),
      resolveUploadRunId(store: store, context: ctx(null), owner: 'owner'),
    ]);
    expect(ids[0], ids[1]);
    expect(ids[2], ids[3]);
    expect(ids[0], isNot(ids[2]));
  });
}
