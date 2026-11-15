import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/authorized_sql.dart' as auth;
import 'package:safetyreport/community/ownership/upload_gate.dart';
import 'package:safetyreport/community/ownership/common_status.dart';
import 'support_summary_test.dart' show blocked;

Map<String, Object?> allowedCtl(String rev) => {
  'state': 'allowed',
  'reason': null,
  'inquiry_id': null,
  'revision': rev,
  'blocked_at': null,
};

Map<String, Object?> refJson([
  String key =
      'cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc',
]) => {
  'source_system': 'safetyreport',
  'source_report_key': key,
  'report_number': 'SPP-202611-00000001',
};
Map<String, Object?> exJson(
  String id, [
  String key =
      'cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc',
]) => {
  'exclusion_id': id,
  'report_ref': refJson(key),
  'reason': 'operator_excluded',
  'revision': '1',
  'created_at': '2026-11-03T10:00:00Z',
};
Map<String, Object?> reJson(String id) => {
  'reupload_id': id,
  'report_ref': refJson('d' * 64),
  'content_revision': '1',
  'identity_version': 1,
  'reason': 'operator_award_to_b',
  'revision': '1',
  'created_at': '2026-11-03T10:00:00Z',
};
const e1 = '44444444-4444-4444-8444-444444444441';
const e2 = '44444444-4444-4444-8444-444444444442';
const r1 = '66666666-6666-4666-8666-666666666661';
Map<String, Object?> page({
  String rev = '1',
  List<Object?> ex = const [],
  List<Object?> re = const [],
  String? nextEx,
  String? nextRe,
  Object? account,
  bool ready = true,
}) => {
  'protocol': 3,
  'ownership_resolution_version': 2,
  'ready': ready,
  'account_upload': account ?? allowedCtl('8'),
  'exclusions_revision': rev,
  'exclusions': ex,
  'next_exclusion_id': nextEx,
  'has_more': nextEx != null || nextRe != null,
  'latest_resolution': {
    'kind': 'exclude_both',
    'revision': '8',
    'resolved_at': '2026-11-03T10:00:00Z',
  },
  'reupload_required': re,
  'next_reupload_id': nextRe,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late CommunityStore store;
  late auth.AuthSessionIdentity? identity;
  late OwnershipUploadGate gate;
  Future<OwnershipUploadGate> capture() async =>
      (await OwnershipUploadGate.forStore(
        store,
        readIdentity: () async => identity,
      ))!;
  Future<void> changeAuth(
    String owner,
    String login, {
    int generation = 2,
  }) async {
    identity = auth.AuthSessionIdentity(owner: owner, loginInstance: login);
    await store.db.update('auth_authority', {
      'owner_id': owner,
      'login_instance': login,
      'auth_generation': generation,
    }, where: 'id=1');
  }

  setUp(() async {
    sqfliteFfiInit();
    dir = await Directory.systemTemp.createTemp('ownership-gate-test-');
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope', 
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
    gate = await capture();
  });
  tearDown(() async {
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });

  test(
    'closed DTO: unknown/old kind, extra field, ready:false never admit',
    () {
      expect(OwnershipStatusPage.parse(page())!.latestKind, 'exclude_both');
      expect(OwnershipStatusPage.parse(page(ready: false)), isNull);
      for (final bad in [
        {...page(), 'extra': 1},
        {
          ...page(),
          'latest_resolution': {
            'kind': 'keep_both',
            'revision': '1',
            'resolved_at': '2026-11-03T10:00:00Z',
          },
        },
        {
          ...page(),
          'latest_resolution': {
            'kind': 'purge_lite',
            'revision': '1',
            'resolved_at': '2026-11-03T10:00:00Z',
          },
        },
        page(ex: [exJson(e1)..['reason'] = 'ownership_excluded']),
        page(re: [reJson(r1)..['reason'] = 'transfer']),
        {...page(), 'has_more': true},
        page(rev: '01'),
      ]) {
        expect(() => OwnershipStatusPage.parse(bad), throwsFormatException);
      }
    },
  );
  test('collector pages both lists with one revision', () async {
    final seen = <List<String?>>[];
    final pages = [
      page(ex: [exJson(e1)], nextEx: e1, nextRe: null),
      page(ex: [exJson(e2, 'e' * 64)], re: [reJson(r1)]),
    ];
    final snap = await OwnershipSnapshotCollector(({
      required snapshotRevision,
      required afterExclusionId,
      required afterReuploadId,
    }) async {
      seen.add([snapshotRevision, afterExclusionId, afterReuploadId]);
      return OwnershipStatusPage.parse(pages[seen.length - 1]);
    }).collect();
    expect(seen, [
      [null, null, null],
      ['1', e1, null],
    ]);
    expect(snap!.exclusions.length, 2);
    expect(snap.reuploads.single.id, r1);
  });
  test('revision change mid-snapshot discards partial and restarts', () async {
    var calls = 0;
    final snap = await OwnershipSnapshotCollector(({
      required snapshotRevision,
      required afterExclusionId,
      required afterReuploadId,
    }) async {
      calls++;
      return OwnershipStatusPage.parse(switch (calls) {
        1 => page(ex: [exJson(e1)], nextEx: e1),
        2 => page(rev: '2', ex: [exJson(e2, 'e' * 64)]),
        _ => page(rev: '2', ex: [exJson(e2, 'e' * 64)]),
      });
    }).collect();
    expect(snap!.revision, '2');
    expect(snap.exclusions.map((e) => e.id), [e2]);
  });
  test('not ready, duplicate id and stuck cursor give no snapshot', () async {
    Future<OwnershipSnapshot?> run(List<Map<String, Object?>?> pages) {
      var i = 0;
      return OwnershipSnapshotCollector(
        ({
          required snapshotRevision,
          required afterExclusionId,
          required afterReuploadId,
        }) async => pages[i] == null
            ? (i++, null).$2
            : OwnershipStatusPage.parse(pages[i++]),
      ).collect();
    }

    expect(await run([null]), isNull);
    expect(
      await run([
        page(ex: [exJson(e1)], nextEx: e1),
        page(ex: [exJson(e1)]),
      ]),
      isNull,
    );
    expect(
      await run([
        page(ex: [exJson(e1)], nextEx: e1),
        page(ex: [exJson(e2, 'e' * 64)], nextEx: e1),
      ]),
      isNull,
    );
  });
  test(
    'guarded atomic apply: lists + control together, no regression',
    () async {
      await gate.accept({
        'account_upload': blocked(),
      }, OwnershipControlSource.status);
      expect((await gate.read())!.blocked, isTrue);
      final snap = OwnershipSnapshot(
        '3',
        allowedCtl('9'),
        [OwnershipExclusion.parse(exJson(e1))],
        [OwnershipReupload.parse(reJson(r1))],
      );
      expect(await gate.acceptSnapshot(snap), isTrue);
      expect((await gate.read())!.blocked, isFalse);
      final stored = (await gate.readSnapshot())!;
      expect(stored.excludedKeys, {
        'cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc',
      });
      expect(stored.reuploads.single.ref.sourceReportKey, 'd' * 64);
      // older snapshot / older control revision cannot regress the state
      expect(
        await gate.acceptSnapshot(
          OwnershipSnapshot('2', allowedCtl('9'), [], []),
        ),
        isFalse,
      );
      expect(
        await gate.acceptSnapshot(
          OwnershipSnapshot('4', allowedCtl('5'), [], []),
        ),
        isFalse,
      );
      expect((await gate.readSnapshot())!.exclusions.length, 1);
      // another owner's late snapshot is not applied to this owner/DB
      await changeAuth('owner-x', 'login-x');
      expect(
        await gate.acceptSnapshot(
          OwnershipSnapshot('9', allowedCtl('20'), [], []),
        ),
        isFalse,
      );
      expect(await gate.readSnapshot(), isNull);
    },
  );
}
