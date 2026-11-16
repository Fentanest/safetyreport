// D206: 동의·재동의·기존 동의자 첫 실행·막혔던 사용자 확인 때 전체 동기화 1회.
// 게이트 확인(refreshNow)은 시작 지점이 아니다 — 과거 동의 grant의 따라잡기를
// 여기서 시작하면 공유 설정·복구·마이그레이션·재개와 중복된다.
// 값 단언: needsCatchup 상태에서도 consent_catchup job 행을 만들지 않는다.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/consent_history.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'fake_account.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory dir;
  late CommunityStore store;
  late FakeAccountServer server;
  late Map<String, Object?> context;
  final dataset = datasetKeyForOfficialId('official');

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.standaloneUsername: 'official',
    });
    setUpSecureStorage();
    dir = await Directory.systemTemp.createTemp('gate-no-double-');
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope',
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    // 새 DB에는 context 행이 없다 — 게이트가 읽는 형태로 직접 만든다.
    await store.setContext({
      'contributor_fingerprint': 'fp-32hex',
      'connection_id': 'conn-1',
      'writer_epoch': 1,
      'dataset_key': dataset,
      'consent_grant_id': 'grant-1',
      'consent_text_sha256': fakePolicyHash,
    });
    context = (await store.activeContext())!;
    await const FlutterSecureStorage().write(
      key: CommunityGate.connectionStorageKey,
      value: jsonEncode({
        'connection_id': context['connection_id'],
        'connection_secret': 'synthetic-secret',
        'dataset_key': dataset,
        'writer_epoch': context['writer_epoch'],
      }),
    );
    server = FakeAccountServer(
      status: () => statusJson()
        ..['official_account'] = {'dataset_key': dataset}
        ..['connection'] = {
          'connection_id': context['connection_id'],
          'status': 'active',
          'bound_to_current_session': true,
        },
    );
  });

  tearDown(() async {
    await CommunityStore.closeForTest('${dir.path}/community.db');
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  CommunityGate gate(StubAuthService auth) {
    final g = CommunityGate(
      checkDataOwner: ownerOk,
      config: testAuthConfig(),
      auth: auth,
      store: store,
      accountClient: server.accountClient(),
      configStatus: () => 'ok',
      appMode: () => 'standalone',
      officialAccountId: () async => 'official',
    );
    addTearDown(g.dispose);
    return g;
  }

  test('refresh with needsCatchup creates no catchup job', () async {
    // 서버 grant가 로컬 따라잡기보다 새것이어도 게이트는 시작하지 않는다.
    // 시작은 공유 설정·복구·마이그레이션·재개가 맡는다.
    await ConsentHistory(store).acceptedExplicitly('fp-32hex');
    await ConsentHistory(store).event(
      'fp-32hex',
      'ok',
      'server-status',
      status: {
        'consent': {'state': 'active'},
      },
      grant: 'grant-1',
    );
    expect(await ConsentHistory(store).needsCatchup('fp-32hex', 'grant-1'), isTrue);
    final auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
    final g = gate(auth);
    expect((await g.refreshNow()).canEnter, isTrue);
    final rows = await store.db.query(
      'meta',
      where: 'key LIKE ?',
      whereArgs: ['consent_catchup:%'],
    );
    expect(rows, isEmpty, reason: '게이트 확인은 시작 지점이 아니다');
  });
}
