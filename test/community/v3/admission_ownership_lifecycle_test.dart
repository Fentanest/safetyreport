// Issue 100: V3 admission ticket ownership, release, expiry, dead-owner
// takeover and refusal lifecycle, verified from the closed local `SR_U2`
// `admissionTicket` records.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/lease_liveness.dart';
import 'package:safetyreport/community/upload/community_uploader.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../support/admission_ledger_verifier.dart';
import '../sharing_fixture.dart';

class _Gate implements CommunityGateCheck {
  _Gate({this.fresh = true, this.throwOnFresh = false});
  bool fresh;
  final bool throwOnFresh;
  @override
  Future<bool> requireFresh() async {
    if (throwOnFresh) throw StateError('gate-boom');
    return fresh;
  }

  @override
  String? get blockedState => fresh ? null : 'verification_required';
  @override
  void invalidate(String reason) {}
}

class _Tokens implements CommunityTokenSource {
  @override
  Future<CommunityTokenResult> getAccessTokenResult({String? rejected}) async =>
      const CommunityTokenResult(CommunityTokenStatus.ok, 'tok1');
}

const _far = '2099-01-01T00:00:00.000Z';
const _past = '2000-01-01T00:00:00.000Z';

LeaseLiveness _deadLiveness() => LeaseLiveness(
  ownPid: 100,
  ownStart: '12345',
  platform: LeasePlatform.proc,
  readProcStat: (_) => null,
  procDirExists: (_) => false,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory dir;
  late CommunityStore store;
  late AdmissionLedgerVerifier verifier;

  CommunityUploader uploaderFor(CommunityStore openStore) => CommunityUploader(
    sharing: AllowedSharing(),
    gate: _Gate(fresh: false),
    tokens: _Tokens(),
    appMode: () async => AppMode.standalone,
    supabaseUrl: 'https://example.supabase.co',
    publishableKey: 'sb_publishable_test',
    clientVersion: '1.3.5',
    openStore: () async => openStore,
  );

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('admission-ledger-');
    store = await CommunityStore.open(
      path: '${dir.path}/community.db',
      scopeRoot: '${dir.path}/community.db.scope',
      factory: databaseFactoryFfi,
    );
    verifier = AdmissionLedgerVerifier();
    RuntimeDiagnostics.enabled = true;
    RuntimeDiagnostics.sink = (line) {
      verifier.feed(line);
    };
    RuntimeDiagnostics.resetAdmissionTicketsForTest();
    RuntimeDiagnostics.resetParticipationForTest();
  });

  tearDown(() async {
    RuntimeDiagnostics.sink = null;
    RuntimeDiagnostics.enabled = true;
    RuntimeDiagnostics.resetAdmissionTicketsForTest();
    try {
      await CommunityStore.closeForTest('${dir.path}/community.db');
    } catch (_) {}
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  int countStage(AdmissionTicketStage stage, AdmissionLeaseKind kind) =>
      verifier.events
          .where(
            (row) =>
                row['stage'] == stage.name && row['lease_kind'] == kind.name,
          )
          .length;

  test(
    'collector/shared/account-change/uploader tickets satisfy A, B and C',
    () async {
      SyncSqlParticipation? held;
      final personal = await SyncOperationAdmission.runPersonal(
        () async {
          final permit = SyncOperationAdmission.issueSqlParticipation();
          expect(permit, isNotNull);
          held = permit;
          final out = await permit!.runSql(() async {
            await store.db.insert('meta', {'key': 'p1', 'value': 'v'});
            return 'sql-ok';
          });
          expect(out, 'sql-ok');
          return 'personal-done';
        },
        'busy',
        openStore: () async => store,
      );
      expect(personal, 'personal-done');
      expect(await store.meta('p1'), 'v');
      expect(verifier.activeCount, 0, reason: 'collector released on exit');

      // Invariant C: the sealed participation can no longer enter SQL.
      var blocked = false;
      try {
        await held!.runSql(() async {
          await store.db.insert('meta', {'key': 'p2', 'value': 'v'});
          return 'unreached';
        });
      } on StateError catch (error) {
        blocked = error.message == 'sync_participation_ended';
      }
      expect(blocked, isTrue);
      verifier.recordSqlEntry(entered: false);
      expect(await store.meta('p2'), isNull);

      final shared = await SyncOperationAdmission.run(
        () async => 'shared-done',
        'busy',
        openStore: () async => store,
      );
      expect(shared, 'shared-done');

      final account = await SyncOperationAdmission.runAccountChange(
        (_) async => 'account-done',
        'busy',
        refreshScope: () async {},
        checkMemory: () {},
        openStore: () async => store,
      );
      expect(account, 'account-done');

      final result = await uploaderFor(store).requestCommunityUpload('manual');
      expect(result.result, 'blocked_gate');
      expect(await store.leaseRow('upload'), isNull);

      verifier.assertAllReleased();
      expect(
        countStage(
          AdmissionTicketStage.acquired,
          AdmissionLeaseKind.personalSync,
        ),
        3,
      );
      expect(
        countStage(
          AdmissionTicketStage.released,
          AdmissionLeaseKind.personalSync,
        ),
        3,
      );
      expect(
        countStage(AdmissionTicketStage.acquired, AdmissionLeaseKind.upload),
        1,
      );
      expect(
        countStage(AdmissionTicketStage.released, AdmissionLeaseKind.upload),
        1,
      );
      // The upload ticket is a different lease-kind owner and never overlapped.
      final uploadTickets = verifier
          .stage(AdmissionTicketStage.acquired)
          .where((row) => row['lease_kind'] == AdmissionLeaseKind.upload.name)
          .map((row) => row['ticket'])
          .toList();
      expect(uploadTickets, hasLength(1));
    },
  );

  test(
    'S4 normal writes log no acquired/released; refusals are logged',
    () async {
      // 1. Normal independent short write: no lifecycle log (issue 100 E2).
      final before = verifier.events.length;
      final written =
          await SyncOperationAdmission.runShortIndependentWrite<String>(
            ({required onTxEnter, required onTxExit}) async {
              return store.transaction((tx) async {
                await onTxEnter(tx);
                await store.setMeta('s4', 'ok', tx);
                await onTxExit(tx);
                return 's4-ok';
              });
            },
            'busy',
            store: store,
          );
      expect(written, 's4-ok');
      expect(
        verifier.events.length,
        before,
        reason: 'S4 normal writes must not log acquired/released',
      );
      expect(await store.leaseRow('personal_sync'), isNull);

      // 2. In-tx contention refusal is logged as busyLeaseInTx.
      await store.db.insert('leases', {
        'name': 'personal_sync',
        'owner': 'other-engine',
        'until': _far,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      final refused =
          await SyncOperationAdmission.runShortIndependentWrite<String>(
            ({required onTxEnter, required onTxExit}) async {
              return store.transaction((tx) async {
                await onTxEnter(tx);
                return 'unreached';
              });
            },
            'busy',
            store: store,
          );
      expect(refused, 'busy');
      verifier.expectRefusal(
        AdmissionLeaseKind.personalSync,
        AdmissionTicketReason.busyLeaseInTx,
      );
      expect(await store.leaseRow('personal_sync'), isNotNull);
      await store.db.delete(
        'leases',
        where: 'name=?',
        whereArgs: ['personal_sync'],
      );

      // 3. An active in-process owner refuses without a new ticket.
      await SyncOperationAdmission.runPersonal(
        () async {
          final beforeActive = verifier.events.length;
          final activeRefused =
              await SyncOperationAdmission.runShortIndependentWrite<String>(
                ({required onTxEnter, required onTxExit}) async => 'unreached',
                'busy',
                store: store,
              );
          expect(activeRefused, 'busy');
          expect(
            verifier.events
                .skip(beforeActive)
                .any(
                  (row) =>
                      row['stage'] == AdmissionTicketStage.refused.name &&
                      row['reason'] == AdmissionTicketReason.busySameZone.name,
                ),
            isTrue,
          );
          return 'collector-done';
        },
        'busy',
        openStore: () async => store,
      );

      // 4. Pre-transaction denial still records a refusal before throwing.
      await store.setMeta('access_explicit_denial_v1', 'consent_revoked');
      await expectLater(
        SyncOperationAdmission.runShortIndependentWrite<String>(
          ({required onTxEnter, required onTxExit}) async => 'unreached',
          'busy',
          store: store,
        ),
        throwsA(isA<SyncAdmissionDenied>()),
      );
      verifier.expectRefusal(
        AdmissionLeaseKind.personalSync,
        AdmissionTicketReason.communityBlocked,
      );
      await store.db.delete(
        'meta',
        where: 'key=?',
        whereArgs: ['access_explicit_denial_v1'],
      );
      verifier.assertAllReleased();
    },
  );

  test('exception and cancellation paths still release exactly once', () async {
    // runPersonal exception
    final exceptionStart = verifier.events.length;
    await expectLater(
      SyncOperationAdmission.runPersonal<void>(
        () async => throw StateError('personal-boom'),
        null,
        openStore: () async => store,
      ),
      throwsA(isA<StateError>()),
    );
    expect(
      verifier.events
          .skip(exceptionStart)
          .where(
            (row) =>
                row['stage'] == AdmissionTicketStage.released.name &&
                row['reason'] == AdmissionTicketReason.exception.name,
          ),
      hasLength(1),
    );

    // runPersonal cancellation requested by the caller.
    final cancelledStart = verifier.events.length;
    await expectLater(
      SyncOperationAdmission.runPersonal<void>(
        () async {
          await SyncOperationAdmission.checkOwnership();
        },
        null,
        openStore: () async => store,
        stopRequested: () => true,
      ),
      throwsA(isA<StateError>()),
    );
    expect(
      verifier.events
          .skip(cancelledStart)
          .where(
            (row) =>
                row['stage'] == AdmissionTicketStage.released.name &&
                row['reason'] == AdmissionTicketReason.cancelled.name,
          ),
      hasLength(1),
    );

    // runAccountChange exception
    final accountStart = verifier.events.length;
    await expectLater(
      SyncOperationAdmission.runAccountChange<void>(
        (_) async => throw StateError('account-boom'),
        null,
        refreshScope: () async {},
        checkMemory: () {},
        openStore: () async => store,
      ),
      throwsA(isA<StateError>()),
    );
    expect(
      verifier.events
          .skip(accountStart)
          .where(
            (row) =>
                row['stage'] == AdmissionTicketStage.released.name &&
                row['reason'] == AdmissionTicketReason.exception.name,
          ),
      hasLength(1),
    );

    // Uploader exception after the early lease is taken.
    final uploadStart = verifier.events.length;
    final uploader = CommunityUploader(
      sharing: AllowedSharing(),
      gate: _Gate(throwOnFresh: true),
      tokens: _Tokens(),
      appMode: () async => AppMode.standalone,
      supabaseUrl: 'https://example.supabase.co',
      publishableKey: 'sb_publishable_test',
      clientVersion: '1.3.5',
      openStore: () async => store,
    );
    final result = await uploader.requestCommunityUpload('manual');
    expect(result.result, 'failed');
    expect(
      verifier.events
          .skip(uploadStart)
          .where(
            (row) =>
                row['stage'] == AdmissionTicketStage.released.name &&
                row['reason'] == AdmissionTicketReason.exception.name,
          ),
      hasLength(1),
    );

    expect(await store.leaseRow('personal_sync'), isNull);
    expect(await store.leaseRow('upload'), isNull);
    verifier.assertAllReleased();
  });

  test(
    'restart simulation: dead/expired takeover, live refusal, renew loss',
    () async {
      // personal_sync dead owner -> takeover(deadOwner) -> acquired -> released
      final dead = _deadLiveness();
      final recovery = CommunityStore.attached(store.db, liveness: dead);
      final deadOwner = 'p1:200:12345:${newUuidV4()}';
      expect(dead.judge(deadOwner), LeaseOwnerLiveness.dead);
      await store.db.insert('leases', {
        'name': 'personal_sync',
        'owner': deadOwner,
        'until': _far,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      expect(
        await SyncOperationAdmission.runPersonal(
          () async => 'dead-takeover',
          'busy',
          openStore: () async => recovery,
        ),
        'dead-takeover',
      );
      verifier.expectTakeover(
        AdmissionLeaseKind.personalSync,
        AdmissionTicketReason.deadOwner,
        holder: AdmissionHolderKind.collector,
      );

      // personal_sync expired row -> takeover(expiredRow).
      await store.db.insert('leases', {
        'name': 'personal_sync',
        'owner': 'other-engine',
        'until': _past,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      expect(
        await SyncOperationAdmission.runPersonal(
          () async => 'expired-takeover',
          'busy',
          openStore: () async => store,
        ),
        'expired-takeover',
      );
      verifier.expectTakeover(
        AdmissionLeaseKind.personalSync,
        AdmissionTicketReason.expiredRow,
      );

      // personal_sync live other owner -> refused(busyLease), no new ticket.
      await store.db.insert('leases', {
        'name': 'personal_sync',
        'owner': 'other-engine',
        'until': _far,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      expect(
        await SyncOperationAdmission.runPersonal(
          () async => 'unreached',
          'busy',
          openStore: () async => store,
        ),
        'busy',
      );
      verifier.expectRefusal(
        AdmissionLeaseKind.personalSync,
        AdmissionTicketReason.busyLease,
      );
      expect((await store.leaseRow('personal_sync'))?['owner'], 'other-engine');
      await store.db.delete(
        'leases',
        where: 'name=?',
        whereArgs: ['personal_sync'],
      );

      // upload dead owner -> takeover(deadOwner) for the uploader lease.
      final uploadDeadOwner = 'p1:200:12345:${newUuidV4()}';
      await store.db.insert('leases', {
        'name': 'upload',
        'owner': uploadDeadOwner,
        'until': _far,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      expect(
        (await uploaderFor(recovery).requestCommunityUpload('manual')).result,
        'blocked_gate',
      );
      verifier.expectTakeover(
        AdmissionLeaseKind.upload,
        AdmissionTicketReason.deadOwner,
        holder: AdmissionHolderKind.uploader,
      );

      // upload expired row -> takeover(expiredRow).
      await store.db.insert('leases', {
        'name': 'upload',
        'owner': 'other-engine',
        'until': _past,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      expect(
        (await uploaderFor(store).requestCommunityUpload('manual')).result,
        'blocked_gate',
      );
      verifier.expectTakeover(
        AdmissionLeaseKind.upload,
        AdmissionTicketReason.expiredRow,
        holder: AdmissionHolderKind.uploader,
      );

      // upload live other owner -> refused(busyLease), no takeover.
      await store.db.insert('leases', {
        'name': 'upload',
        'owner': 'other-engine',
        'until': _far,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      final busy = await uploaderFor(store).requestCommunityUpload('manual');
      expect(busy.result, 'busy_other_run');
      verifier.expectRefusal(
        AdmissionLeaseKind.upload,
        AdmissionTicketReason.busyLease,
      );
      expect((await store.leaseRow('upload'))?['owner'], 'other-engine');
      await store.db.delete('leases', where: 'name=?', whereArgs: ['upload']);

      // renewLease loses the row -> expired(renewLost) instead of released.
      await SyncOperationAdmission.runAccountChange(
        (_) async {
          await store.db.update(
            'leases',
            {'owner': 'other-engine', 'until': _far},
            where: 'name=?',
            whereArgs: ['personal_sync'],
          );
          await Future<void>.delayed(const Duration(milliseconds: 200));
          return 'renew-lost';
        },
        'busy',
        refreshScope: () async {},
        checkMemory: () {},
        openStore: () async => store,
        heartbeatInterval: const Duration(milliseconds: 10),
      );
      expect(
        verifier.events.where(
          (row) =>
              row['stage'] == AdmissionTicketStage.expired.name &&
              row['reason'] == AdmissionTicketReason.renewLost.name,
        ),
        isNotEmpty,
      );

      verifier.assertAllReleased();
    },
  );

  test(
    'removal control: the verifier rejects duplicate acquire and missing release',
    () {
      String line({
        required String stage,
        required int? ticket,
        String lease = 'personalSync',
        String holder = 'collector',
        String reason = 'normal',
      }) =>
          'SR_U2 ${jsonEncode({'v': 1, 'pid': 1, 'source': 'h:0123456789abcdef', 'seq': 1, 'event': 'admissionTicket', 'stage': stage, 'lease_kind': lease, 'holder_kind': holder, 'ticket': ?ticket, 'reason': reason})}';

      final duplicate = AdmissionLedgerVerifier()
        ..feed(line(stage: 'acquired', ticket: 1));
      expect(
        () => duplicate.feed(line(stage: 'acquired', ticket: 2)),
        throwsA(isA<StateError>()),
      );

      final leaked = AdmissionLedgerVerifier()
        ..feed(line(stage: 'acquired', ticket: 1));
      expect(() => leaked.assertAllReleased(), throwsA(isA<StateError>()));

      final closed = AdmissionLedgerVerifier()
        ..feed(line(stage: 'takeover', ticket: 1, reason: 'deadOwner'))
        ..feed(line(stage: 'acquired', ticket: 1))
        ..feed(line(stage: 'released', ticket: 1));
      closed.assertAllReleased();

      // A privacy violation is detected, not normalized away.
      expect(
        () => AdmissionLedgerVerifier().feed(
          'SR_U2 ${jsonEncode({'v': 1, 'pid': 1, 'source': 'h:0123456789abcdef', 'seq': 1, 'event': 'admissionTicket', 'stage': 'acquired', 'lease_kind': 'personalSync', 'holder_kind': 'collector', 'ticket': 1, 'reason': 'normal', 'lease_owner': 'p1:1:2:3'})}',
        ),
        throwsA(isA<StateError>()),
      );
    },
  );

  test(
    'a throwing diagnostic sink cannot break admission control flow',
    () async {
      RuntimeDiagnostics.sink = (_) => throw StateError('sink-boom');
      final result = await SyncOperationAdmission.runPersonal(
        () async => 'still-works',
        'busy',
        openStore: () async => store,
      );
      expect(result, 'still-works');
      expect(await store.leaseRow('personal_sync'), isNull);
      expect(SyncOperationAdmission.hasOwner, isFalse);
    },
  );
}
