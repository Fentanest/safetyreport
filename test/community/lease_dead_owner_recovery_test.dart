import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/lease_liveness.dart';
import 'package:safetyreport/community/upload/upload_background.dart';
import 'package:safetyreport/community/v3/product_authority.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';

import 'auth/auth_fence_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const dead = 'p1:999999:12345:11111111-1111-4111-8111-111111111111';
  const legacy = 'run:11111111-1111-4111-8111-111111111111:manual';
  const unknown = 'p1:999998:12345:11111111-1111-4111-8111-111111111111';
  const duration = Duration(minutes: 5);
  final liveness = LeaseLiveness(
    ownPid: 100,
    ownStart: '45678',
    platform: LeasePlatform.proc,
    readProcStat: (_) => null,
    procDirExists: (pid) => pid == 999998,
  );
  late FenceFixture fixture;
  late CommunityStore store;

  setUp(() async {
    fixture = FenceFixture();
    await fixture.open();
    store = CommunityStore.attached(fixture.store.db, liveness: liveness);
  });
  tearDown(() => fixture.close());

  for (final name in ['upload', 'personal_sync']) {
    test('$name can take over only from a proven dead process', () async {
      final claimant = liveness.mint();
      for (final (holder, canTakeOver) in [
        (dead, true),
        (liveness.mint(), false),
        (legacy, false),
        (unknown, false),
      ]) {
        expect(await store.acquireLease(name, holder, duration), isTrue);
        expect(await store.acquireLease(name, claimant, duration), canTakeOver);
        await store.releaseLease(name, holder);
        if (canTakeOver) {
          expect((await store.leaseRow(name))?['owner'], claimant);
          await store.releaseLease(name, claimant);
        }
      }
    });
  }

  test('upload and sync readers ignore dead holders only', () async {
    final now = DateTime.now();
    for (final holder in [dead, liveness.mint(), legacy, unknown]) {
      await store.acquireLease('upload', holder, duration);
      await store.acquireLease('personal_sync', holder, duration);
      expect(
        await activeUploadLeaseUntil(store, now),
        holder == dead ? isNull : isNotNull,
      );
      expect(
        await SyncOperationAdmission.busyRemaining(
          openStore: () async => store,
        ),
        holder == dead ? isNull : isNotNull,
      );
      await store.releaseLease('upload', holder);
      await store.releaseLease('personal_sync', holder);
    }
  });

  test(
    'account change takes over a dead lease and respects a live lease',
    () async {
      Future<bool> change() => SyncOperationAdmission.runAccountChange(
        (guard) async {
          await guard.check();
          expect(guard.leaseToken, startsWith('p1:'));
          return true;
        },
        false,
        checkMemory: () {},
        refreshScope: () async {},
        openStore: () async => store,
      );
      final live = liveness.mint();
      await store.acquireLease('personal_sync', live, duration);
      expect(await change(), isFalse);
      expect((await store.leaseRow('personal_sync'))?['owner'], live);
      await store.releaseLease('personal_sync', live);
      await store.acquireLease('personal_sync', dead, duration);
      expect(await change(), isTrue);
      expect(await store.leaseRow('personal_sync'), isNull);
    },
  );

  test(
    'verifyRead ignores an abandoned lease and respects a live lease',
    () async {
      final fingerprint = sha256
          .convert(utf8.encode('sr-community-account|v1|A'))
          .toString()
          .substring(0, 32);
      await store.setContext({'contributor_fingerprint': fingerprint});
      await AuthExecutionContext.run(fixture.native, (_) async {
        await NormalProductAuthority.run(
          store: store,
          owner: 'A',
          readSession: fixture.readSession,
          isSharingActive: () async => true,
          body: (writer) async {
            await store.acquireLease('personal_sync', dead, duration);
            expect(await writer.verifyRead((_) async => 'read'), 'read');
            await writer.atomic((_) async {});
            final live = liveness.mint();
            await store.acquireLease('personal_sync', live, duration);
            final busy = isA<V3Failure>().having(
              (failure) => failure.code,
              'code',
              'normal_admission_busy',
            );
            await expectLater(writer.verifyRead((_) async {}), throwsA(busy));
            await expectLater(writer.atomic((_) async {}), throwsA(busy));
          },
        );
      });
    },
  );
}
