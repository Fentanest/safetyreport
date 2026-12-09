// Q4 (issue 128): the ownership gate must not open a write transaction when
// the transaction would write nothing. Each test counts calls into the two SQL
// wrappers the gate was built with: `sql` is the write transaction, `sqlRead`
// is the read-only judgement. Removing a read-first guard makes `sql` run, so
// the `sql == 0` assertions below are the removal control.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/authorized_sql.dart' as auth;
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/ownership/common_status.dart';
import 'package:safetyreport/community/ownership/upload_gate.dart';

import 'support_summary_test.dart' show blocked;

Map<String, Object?> allowed(String rev) => {
  'state': 'allowed',
  'reason': null,
  'inquiry_id': null,
  'revision': rev,
  'blocked_at': null,
};

Map<String, Object?> blockedAt(String rev) => {
  ...blocked(),
  'revision': rev,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late CommunityStore store;
  late auth.AuthSessionIdentity identity;
  late OwnershipUploadGate gate;
  var sqlCalls = 0;
  var readCalls = 0;

  Map<String, Object?> response(Map<String, Object?> control) => {
    'account_upload': control,
  };

  OwnershipReportRef ref(String id) =>
      OwnershipReportRef(id, null);

  OwnershipSnapshot snapshot(
    String revision,
    String controlRevision, {
    List<OwnershipReupload> reuploads = const [],
  }) => OwnershipSnapshot(
    revision,
    allowed(controlRevision),
    const [],
    reuploads,
  );

  setUp(() async {
    sqfliteFfiInit();
    dir = await Directory.systemTemp.createTemp('ownership-read-first-');
    store = await CommunityStore.open(
      scopeRoot: '${dir.path}/community.db.scope',
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    await store.setMeta('db_incarnation', 'db-fixture');
    await store.db.execute(AuthCommitFence.schema);
    identity = const auth.AuthSessionIdentity(
      owner: 'owner-b',
      loginInstance: 'login-b',
    );
    await store.db.insert('auth_authority', {
      'id': 1,
      'format_version': 1,
      'db_incarnation': 'db-fixture',
      'auth_generation': 1,
      'phase': 'stable',
      'owner_id': 'owner-b',
      'login_instance': 'login-b',
    });
    sqlCalls = 0;
    readCalls = 0;
    gate = OwnershipUploadGate(
      owner: identity.owner,
      loginInstance: identity.loginInstance,
      dbNamespace: 'db-fixture',
      readIdentity: () async => identity,
      current: () async => true,
      sql: <T>(action) {
        sqlCalls++;
        return store.transaction<T>((tx) => action(tx));
      },
      sqlRead: <T>(action) {
        readCalls++;
        return store.db.transaction<T>((tx) => action(tx));
      },
    );
  });

  tearDown(() async {
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });

  void resetCounts() {
    sqlCalls = 0;
    readCalls = 0;
  }

  test('beginStatusProbe on an allowed account writes nothing', () async {
    expect(await gate.accept(response(allowed('1')), OwnershipControlSource.status), isTrue);
    resetCounts();
    expect(await gate.beginStatusProbe(now: DateTime.utc(2026, 12, 9)), isTrue);
    expect(sqlCalls, 0, reason: 'allowed probe has nothing to persist');
    expect(readCalls, greaterThanOrEqualTo(1));
  });

  test('beginStatusProbe writes once for a due blocked probe, never twice', () async {
    expect(await gate.accept(response(blockedAt('7')), OwnershipControlSource.status), isTrue);
    resetCounts();
    final t0 = DateTime.utc(2026, 12, 9, 10);
    expect(await gate.beginStatusProbe(now: t0), isTrue);
    expect(sqlCalls, 1, reason: 'a due probe records its timestamp');

    resetCounts();
    expect(
      await gate.beginStatusProbe(now: t0.add(const Duration(seconds: 1))),
      isFalse,
    );
    expect(sqlCalls, 0, reason: 'a throttled probe has nothing to persist');
    expect(readCalls, greaterThanOrEqualTo(1));
  });

  test('_accept at or below the stored revision writes nothing', () async {
    expect(await gate.accept(response(allowed('5')), OwnershipControlSource.status), isTrue);
    resetCounts();
    expect(await gate.accept(response(allowed('5')), OwnershipControlSource.status), isFalse);
    expect(sqlCalls, 0, reason: 'an equal revision cannot change the stored one');
    expect(readCalls, greaterThanOrEqualTo(1));

    resetCounts();
    expect(await gate.accept(response(allowed('4')), OwnershipControlSource.status), isFalse);
    expect(sqlCalls, 0);

    resetCounts();
    expect(await gate.accept(response(allowed('6')), OwnershipControlSource.status), isTrue);
    expect(sqlCalls, 1, reason: 'a higher revision applies');
  });

  test('_recordFloor writes only for a higher observed floor', () async {
    // An allowed control from a receipts/submit body only records the floor.
    expect(
      await gate.accept(response(allowed('3')), OwnershipControlSource.receipts),
      isFalse,
    );
    resetCounts();
    expect(
      await gate.accept(response(allowed('3')), OwnershipControlSource.receipts),
      isFalse,
    );
    expect(sqlCalls, 0, reason: 'a repeated floor is already stored');
    expect(readCalls, greaterThanOrEqualTo(1));

    resetCounts();
    expect(
      await gate.accept(response(allowed('2')), OwnershipControlSource.receipts),
      isFalse,
    );
    expect(sqlCalls, 0, reason: 'a lower floor never overwrites');

    resetCounts();
    expect(
      await gate.accept(response(allowed('4')), OwnershipControlSource.receipts),
      isFalse,
    );
    expect(sqlCalls, 1, reason: 'a higher observed floor is recorded');
  });

  test('pendingReuploads writes only when it can prune bookkeeping', () async {
    final r1 = OwnershipReupload(
      '11111111-1111-4111-8111-111111111111',
      ref('a' * 64),
      '1',
      '1',
      '2026-12-09T00:00:00Z',
    );
    await gate.acceptSnapshot(snapshot('1', '5', reuploads: [r1]));

    resetCounts();
    final listed = await gate.pendingReuploads();
    expect(listed.map((r) => r.id), ['11111111-1111-4111-8111-111111111111']);
    expect(sqlCalls, 0, reason: 'no stale bookkeeping to forget');
    expect(readCalls, greaterThanOrEqualTo(1));

    // A done entry for a requirement the server no longer lists is stale: the
    // call must write the pruned map.
    final r2 = OwnershipReupload(
      '22222222-2222-4222-8222-222222222222',
      ref('b' * 64),
      '1',
      '1',
      '2026-12-09T00:00:00Z',
    );
    await store.transaction((tx) => gate.markReuploadQueued(tx, r2));
    resetCounts();
    expect((await gate.pendingReuploads()).map((r) => r.id), [
      '11111111-1111-4111-8111-111111111111',
    ]);
    expect(sqlCalls, 1, reason: 'stale reupload bookkeeping is pruned');
  });
}
