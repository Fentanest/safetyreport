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
      final sqlOwner =
          (await store().leaseRow('personal_sync'))!['owner'] as String;
      expect(sqlOwner, endsWith('-sql'));
      final liveness = LeaseLiveness.system;
      if (liveness.ownStart != 'x') {
        expect(liveness.judge(sqlOwner), LeaseOwnerLiveness.alive);
      }
      final pending = sync(() async {
        expect(release.isCompleted, isTrue);
        final lease = await store().leaseRow('personal_sync');
        expect(lease!['owner'], startsWith('p1:'));
        expect(lease['owner'], isNot(endsWith('-sql')));
        return 'started';
      });
      release.complete();
      expect(await pending, 'started');
      expect(await sql, 'stored');
      expect(await store().leaseRow('personal_sync'), isNull);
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

  Future<void> seed(String owner) async {
    expect(
      await store().acquireLease(
        'personal_sync',
        owner,
        SyncOperationAdmission.leaseDuration,
      ),
      isTrue,
    );
  }

  test(
    'another engine hands over after committing its SQL lease release',
    () async {
      final owner = '${LeaseLiveness.system.mint()}-sql';
      await seed(owner);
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
      final owner = '${LeaseLiveness.system.mint()}-sql';
      await seed(owner);
      final name = 'personal_sync.done:$owner';
      final messages = ReceivePort();
      final request = Completer<Object?>();
      final subscription = messages.listen(request.complete);
      expect(
        IsolateNameServer.registerPortWithName(messages.sendPort, name),
        isTrue,
      );
      addTearDown(() async {
        IsolateNameServer.removePortNameMapping(name);
        await subscription.cancel();
        messages.close();
      });
      expect(await sync().timeout(const Duration(seconds: 3)), 'busy');
      expect(request.isCompleted, isTrue);
      expect(
        await request.future,
        isA<(String, SendPort)>().having(
          (request) => request.$1,
          'owner',
          owner,
        ),
      );
      expect((await store().leaseRow('personal_sync'))?['owner'], owner);
    },
  );

  test(
    'another engine running sync is busy and reports its remaining time',
    () async {
      final owner = LeaseLiveness.system.mint();
      await seed(owner);
      expect(await sync(), 'busy');
      final remaining = await SyncOperationAdmission.busyRemaining(
        openStore: open,
      );
      expect(remaining, greaterThan(const Duration(minutes: 4)));
      expect(remaining, lessThanOrEqualTo(const Duration(minutes: 5)));
    },
  );

  test('another process that has ended does not block personal sync', () async {
    final local = LeaseLiveness.system;
    if (local.ownStart == 'x' || local.platform != LeasePlatform.proc) return;
    // Same PID, different start marker models PID reuse.
    await seed('p1:${local.ownPid}:${local.ownStart}0:${newUuidV4()}');
    expect(await sync(), 'started');
    expect(await store().leaseRow('personal_sync'), isNull);
  });

  test('a dead short SQL owner does not block personal sync', () async {
    final liveness = LeaseLiveness(
      ownPid: 100,
      ownStart: '12345',
      platform: LeasePlatform.proc,
      readProcStat: (_) => null,
      procDirExists: (_) => false,
    );
    final recoveryStore = CommunityStore.attached(
      store().db,
      liveness: liveness,
    );
    final owner = 'p1:200:12345:${newUuidV4()}-sql';
    expect(liveness.judge(owner), LeaseOwnerLiveness.dead);
    await seed(owner);
    expect(
      await SyncOperationAdmission.runPersonal(
        () async => 'started',
        'busy',
        openStore: () async => recoveryStore,
      ),
      'started',
    );
    expect(await store().leaseRow('personal_sync'), isNull);
  });
}
