import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/lease_liveness.dart';
import 'package:safetyreport/community/upload/upload_lease.dart';

import '../auth/auth_fence_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FenceFixture fixture;
  late CommunityStore store;

  setUp(() async {
    fixture = FenceFixture();
    await fixture.open(seed: false);
    store = fixture.store;
  });

  tearDown(() => fixture.close());

  test('the upload lease outlives two response windows', () {
    expect(uploadLeaseDuration, const Duration(seconds: 120));
    expect(uploadLeaseRenewBefore, lessThan(uploadLeaseDuration));
    expect(
      uploadLeaseDuration.inMilliseconds,
      greaterThan(uploadRequestResponseLimit.inMilliseconds * 2),
    );
  });

  test('acquireLease records the shared duration', () async {
    final owner = LeaseLiveness.system.mint();
    expect(
      await store.acquireLease('upload', owner, uploadLeaseDuration),
      isTrue,
    );
    final until = DateTime.parse(
      (await store.leaseRow('upload'))!['until'] as String,
    );
    expect(
      until.difference(DateTime.now().toUtc()).inSeconds,
      closeTo(uploadLeaseDuration.inSeconds, 2),
    );
  });

  test(
    'a live owner keeps the lease; only expiry lets a successor in',
    () async {
      final owner = LeaseLiveness.system.mint();
      final successor = LeaseLiveness.system.mint();
      expect(
        await store.acquireLease('upload', owner, uploadLeaseDuration),
        isTrue,
      );
      expect(
        await store.acquireLease('upload', successor, uploadLeaseDuration),
        isFalse,
        reason: 'a same-process live owner must not be stolen',
      );
      expect(
        await store.renewLease('upload', owner, uploadLeaseDuration),
        isTrue,
      );
      expect(
        await store.acquireLease('upload', successor, uploadLeaseDuration),
        isFalse,
      );

      await store.db.update(
        'leases',
        {'until': isoUtc(DateTime.now().subtract(const Duration(seconds: 1)))},
        where: 'name=?',
        whereArgs: ['upload'],
      );
      expect(
        await store.acquireLease('upload', successor, uploadLeaseDuration),
        isTrue,
        reason: 'an expired lease is the recovery boundary',
      );
      expect(
        await store.renewLease('upload', owner, uploadLeaseDuration),
        isFalse,
        reason: 'the frozen original must not renew after takeover',
      );
    },
  );
}
