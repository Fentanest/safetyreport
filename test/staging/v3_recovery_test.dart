import '../community/sharing_fixture.dart';
import 'dart:io';
import 'dart:async';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/upload/upload_background.dart';
import 'package:safetyreport/community/v3/upload.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/services/app_storage_scope.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import '../community/v3/upload_test.dart' as fixture;

class Auth extends CommunityAuthService {
  String owner = 'owner';
  @override
  Future<String?> sessionUserId() async => owner;
  @override
  Future<String?> sessionFingerprint() async =>
      owner == 'owner' ? 'fp' : 'other';
}

class LimitedApi extends fixture.Api {
  bool limited = true;
  @override
  Future<Map<String, Object?>> post(
    String route,
    Map<String, Object?> body, {
    bool compressed = false,
  }) async {
    if (limited) {
      throw const V3Failure(
        'rate_limited',
        retryable: true,
        retryAfter: Duration(minutes: 20),
      );
    }
    return super.post(route, body, compressed: compressed);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (!isStagingBuild) return;
  late Directory dir;
  late CommunityStore store;
  late SqlV3State state;
  late Auth auth;
  Future<void> reopen() async {
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope', 
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    state = SqlV3State(
      store.db,
      v3StateScope(
        owner: 'owner',
        dataset: 'a' * 64,
        local: await store.localDatasetId(),
      ),
    );
    await state.initialize();
  }

  setUp(() async {
    sqfliteFfiInit();
    dir = await Directory.systemTemp.createTemp('v3-recovery-');
    await reopen();
    auth = Auth();
    CommunityAuthService.instance = auth;
    await store.setContext({
      'contributor_fingerprint': 'fp',
      'connection_id': 'connection',
      'writer_epoch': 7,
      'dataset_key': 'a' * 64,
      'consent_grant_id': 'grant',
      'policy_version': 'test',
      'consent_text_sha256': 'hash',
      'source_app': 'safetyreport-mobile',
      'source_mode': 'standalone',
    });
  });
  tearDown(() async {
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });
  Future<Map<String, int>> run(fixture.Api api, DateTime now) =>
      V3Upload(
        runId: () async => '11111111-1111-4111-8111-111111111111',
        api: api,
        state: state,
        session: () async => fixture.issued(),
        sequence: (_) async => 1,
        sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
        current: () async => true,
        now: () => now,
      ).run(
        inputs: [fixture.input()],
        version: '2.7.0',
        trigger: 'recovery',
        datasetKey: 'a' * 64,
      );

  test(
    'first response loss survives DB reopen and background recovery replays identical bytes',
    () async {
      final api = fixture.Api()..lose = true;
      final now = DateTime.now().toUtc();
      await expectLater(run(api, now), throwsA(isA<TimeoutException>()));
      await CommunityStore.closeForTest(store.path);
      await reopen();
      expect(
        await recoveryDue(store, sharing: AllowedSharing(), now: now.add(const Duration(seconds: 2))),
        true,
      );
      await run(api, now);
      expect(api.sent[1], api.sent[0]);
      expect(
        await recoveryDue(store, sharing: AllowedSharing(), now: now.add(const Duration(minutes: 14))),
        false,
      );
      expect(
        await recoveryDue(store, sharing: AllowedSharing(), now: now.add(const Duration(minutes: 16))),
        true,
      );
      api.receiptState = 'published';
      await run(api, now.add(const Duration(minutes: 16)));
      expect(
        await recoveryDue(store, sharing: AllowedSharing(), now: now.add(const Duration(days: 1))),
        false,
      );
    },
  );

  test(
    '429 clock survives reopen and cannot leak across owner or dataset',
    () async {
      final api = LimitedApi();
      final now = DateTime.now().toUtc();
      await expectLater(run(api, now), throwsA(isA<V3Failure>()));
      await CommunityStore.closeForTest(store.path);
      await reopen();
      expect(
        await recoveryDue(store, sharing: AllowedSharing(), now: now.add(const Duration(minutes: 19))),
        false,
      );
      expect(
        await recoveryDue(store, sharing: AllowedSharing(), now: now.add(const Duration(minutes: 21))),
        true,
      );
      auth.owner = 'other';
      expect(
        await recoveryDue(store, sharing: AllowedSharing(), now: now.add(const Duration(days: 1))),
        false,
      );
      auth.owner = 'owner';
      await store.rotateDataset('test');
      expect(
        await recoveryDue(store, sharing: AllowedSharing(), now: now.add(const Duration(days: 1))),
        false,
      );
    },
  );
}
