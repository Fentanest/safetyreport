import 'dart:async';
import 'dart:isolate';
import 'dart:ui' show IsolateNameServer;

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/lease_liveness.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';

import '../community/auth/auth_fence_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FenceFixture fixture;
  CommunityStore store() => fixture.store;
  Future<CommunityStore> open() async => store();
  Future<String> sync([Future<String> Function()? run]) =>
      SyncOperationAdmission.runPersonal(
        run ?? () async => 'started',
        'busy',
        openStore: open,
      );

  setUp(() async {
    fixture = FenceFixture();
    await fixture.open();
  });
  tearDown(() => fixture.close());

  test('personal sync waits for local SQL to finish before entering', () async {
    final started = Completer<void>();
    final release = Completer<void>();
    final sql = SyncOperationAdmission.run(
      () async {
        started.complete();
        await release.future;
        return 'stored';
      },
      'busy',
      openStore: open,
    );
    await started.future;
    try {
      final pending = sync(() async {
        expect(release.isCompleted, isTrue);
        final lease = await store().leaseRow('personal_sync');
        expect(lease!['owner'], startsWith('p1:'));
        return 'started';
      });
      release.complete();
      expect(await pending, 'started');
      expect(await sql, 'stored');
      expect(await store().meta('personal_sync_kind'), isNull);
    } finally {
      if (!release.isCompleted) release.complete();
      await sql;
    }
  });

  test('another local sync is immediately busy', () async {
    final started = Completer<void>();
    final release = Completer<void>();
    final first = sync(() async {
      started.complete();
      await release.future;
      return 'first';
    });
    await started.future;
    try {
      expect(await sync(), 'busy');
      expect(
        SyncOperationAdmission.busyMessage(null),
        '다른 동기화가 진행 중이에요. 끝나면 다시 눌러 주세요.',
      );
    } finally {
      release.complete();
      expect(await first, 'first');
    }
  });

  Future<void> seed(String owner, String kind) =>
      store().transaction((tx) async {
        expect(
          await store().acquireLease(
            'personal_sync',
            owner,
            SyncOperationAdmission.leaseDuration,
            executor: tx,
          ),
          isTrue,
        );
        await store().setMeta('personal_sync_kind', '$owner:$kind', tx);
      });

  test(
    'another engine hands over after committing its SQL lease release',
    () async {
      final owner = LeaseLiveness.system.mint();
      await seed(owner, 'sql');
      final name = 'personal_sync.done:$owner';
      final handedOff = Completer<void>();
      final messages = ReceivePort();
      final request = messages.listen((Object? message) async {
        final (String waitingFor, SendPort reply) =
            message as (String, SendPort);
        expect(waitingFor, owner);
        await store().releaseLease('personal_sync', owner);
        reply.send(true);
        handedOff.complete();
      });
      expect(
        IsolateNameServer.registerPortWithName(messages.sendPort, name),
        isTrue,
      );
      addTearDown(() async {
        IsolateNameServer.removePortNameMapping(name);
        await request.cancel();
        messages.close();
      });
      expect(await sync(), 'started');
      await handedOff.future;
      expect(await store().leaseRow('personal_sync'), isNull);
    },
  );

  test(
    'an unresponsive short operation is bounded and keeps its lease',
    () async {
      final owner = LeaseLiveness.system.mint();
      await seed(owner, 'sql');
      final name = 'personal_sync.done:$owner';
      final messages = ReceivePort();
      expect(
        IsolateNameServer.registerPortWithName(messages.sendPort, name),
        isTrue,
      );
      addTearDown(() {
        IsolateNameServer.removePortNameMapping(name);
        messages.close();
      });
      expect(await sync().timeout(const Duration(seconds: 3)), 'busy');
      expect((await store().leaseRow('personal_sync'))?['owner'], owner);
    },
  );

  test(
    'another engine running sync is busy and reports its remaining time',
    () async {
      final owner = LeaseLiveness.system.mint();
      await seed(owner, 'sync');
      expect(await sync(), 'busy');
      final remaining = await SyncOperationAdmission.busyRemaining(
        openStore: open,
      );
      expect(remaining, greaterThan(const Duration(minutes: 4)));
      expect(remaining, lessThanOrEqualTo(const Duration(minutes: 5)));
    },
  );

  test('kind from a stale owner cannot classify a live sync as SQL', () async {
    final owner = LeaseLiveness.system.mint();
    await seed(owner, 'sync');
    await store().setMeta(
      'personal_sync_kind',
      '${LeaseLiveness.system.mint()}:sql',
    );
    expect(await sync(), 'busy');
    expect((await store().leaseRow('personal_sync'))?['owner'], owner);
  });

  test('another process that has ended does not block personal sync', () async {
    final local = LeaseLiveness.system;
    if (local.ownStart == 'x' || local.platform != LeasePlatform.proc) return;
    // Same PID, different start marker models PID reuse.
    await seed('p1:${local.ownPid}:${local.ownStart}0:${newUuidV4()}', 'sync');
    expect(await sync(), 'started');
    expect(await store().leaseRow('personal_sync'), isNull);
  });
}
