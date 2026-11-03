// D71 owner adapters. Business decisions stay in the approved owner entrypoints;
// this file supplies the original prepared ticket/runner and domain inputs.
library;

import 'dart:typed_data';
import 'package:community_attestation/community_attestation.dart';
import 'package:http/http.dart' as http;
import 'package:sqflite/sqflite.dart';
import '../../../services/community_auth_config.dart';
import '../../../services/community_auth_service.dart';
import '../../auth/authorized_sql.dart' as auth;
import '../../auth/product_auth_fence.dart';
import '../../attestation/session_contract.dart';
import '../../catchup/catchup_model.dart';
import '../../capture/raw_capture_source.dart';
import '../../catchup/campaign_board_builder.dart';
import '../../challenge/challenge_coordinator.dart';
import '../../challenge/challenge_gate.dart';
import '../../challenge/challenge_http.dart';
import '../../challenge/challenge_join.dart';
import '../../challenge/challenge_store.dart';
import '../../challenge/challenge_worker.dart';
import '../../community_store.dart';
import '../../consent_catchup.dart';
import '../../upload_pause.dart';
import '../../v3/app_runtime.dart';
import '../../v3/client.dart';
import '../../v3/persistence.dart';
import '../../v3/run_identity.dart';
import '../../v3/wire.dart';
import '../campaign_run_adapter.dart';
import '../campaign_coordinator.dart';
import '../campaign_sender.dart';
import '../campaign_store.dart';
import '../control/control_executor.dart';
import '../control/control_channel.dart';
import '../control/control_types.dart';
import '../reconcile_attempt_view.dart';
import '../reconcile_due.dart';
import '../reconcile_gc.dart';
import '../reconcile_lane.dart';
import '../reconcile_model.dart';
import '../reconcile_rec_store.dart';
import '../run_key.dart';
import 'slice_runner.dart';
import 'slice_unit_registry.dart';
import 'unit_scope_fence.dart';

/// External boundaries only; tests replace transport/signing/session issuance,
/// never the owner body, SQL authority, or business decisions.
class SliceProductIo {
  SliceProductIo({auth.AuthSessionReader? sessionReader})
    : _sessionReader = sessionReader ?? ProductAuthSessionReader();
  final auth.AuthSessionReader _sessionReader;
  http.Client openClient() => http.Client();
  Future<RawSnapshotLoad> loadRaw(String id) => loadStoredRawSnapshot(id);
  Future<auth.AuthSessionIdentity?> identity() => _sessionReader.readIdentity();
  Future<String?> token({String? rejected}) async =>
      (await CommunityAuthService.instance.getAccessTokenResult(
        rejected: rejected,
      )).accessToken;
  Future<Uint8List> sign(Uint8List bytes) =>
      const AndroidAttestationProvider().sign(bytes);
  Future<int> sequence(String sessionId) =>
      const AndroidAttestationProvider().nextSequence(v3Hash(sessionId));
  V3Http api(http.Client client, Future<bool> Function() current) {
    final config = CommunityAuthConfig.fromEnvironment;
    return V3Http(
      origin: config.supabaseUrl,
      publicKey: config.publishableKey,
      client: client,
      current: current,
      token: token,
    );
  }

  Future<IssuedUploadSession> issue({
    required CommunityStore store,
    required auth.UnitAuthSession unit,
    required CampaignRunKey key,
    required Map<String, Object?> context,
    required http.Client client,
    required V3Http api,
    required Future<bool> Function() current,
  }) async {
    final service = CommunityAuthService.instance;
    final identity = await service.workLogIdentity();
    if (identity == null ||
        identity.owner != unit.ticket.ownerId ||
        !await current()) {
      throw const auth.AuthUnavailable('auth_session_mismatch');
    }
    final runtime = V3AppRuntime.attached(
      auth: service,
      identity: identity,
      client: client,
      api: api,
      store: store,
    )..scopeCurrent = current;
    final scope = v3StateScope(
      owner: key.accountId,
      dataset: key.datasetKey,
      local: key.localDatasetId,
    );
    final state = authorizedV3StateRoot(
      database: store.db,
      ticket: unit.ticket,
      write: unit.write,
      scope: scope,
    );
    return issueV3UploadSession(
      api: api,
      state: state,
      context: context,
      owner: key.accountId,
      prove: (onAttemptId) => runtime.prove(
        'upload',
        context: context,
        writeRunner: unit.write,
        onAttemptId: onAttemptId,
      ),
      current: current,
      runId: () async {
        final snapshot = await W4CampaignRunIdAdapter(
          store: store,
          writeRunner: unit.write,
          owner: key.accountId,
          sessionOwner: () async => (await this.identity())?.owner,
          sessionLoginEpoch: () async => (await this.identity())?.loginInstance,
        ).resolveSnapshot(key);
        if (snapshot == null) {
          throw const V3Failure('context_mismatch', retryable: false);
        }
        return snapshot.runId;
      },
    );
  }
}

final _reopened = Expando<bool>('D71 actual Database connections');

class ProductSliceUnit extends SliceUnit {
  ProductSliceUnit(this.name, this.store, this.io, this.verify);
  @override
  final String name;
  final CommunityStore store;
  final SliceProductIo io;
  final Future<bool> Function() verify;
  DateTime now(SliceContext c) =>
      DateTime.fromMillisecondsSinceEpoch(c.sampleNowMs, isUtc: true);

  @override
  Future<Map<String, Object?>> authScope(SliceContext c) async {
    final context = await store.activeContext();
    return {
      'fingerprint': context?['contributor_fingerprint'],
      'dataset': context?['dataset_key'],
      'local': await store.localDatasetId(),
      'connection': context?['connection_id'],
      'epoch': context?['writer_epoch'],
      'grant': context?['consent_grant_id'],
    };
  }

  @override
  Future<bool> gateAllows(SliceContext c) async {
    if (name == 'U-C.local' || name == 'U-G') return true;
    if (!await verify()) return false;
    if (name != 'U-N') return true;
    return ConsentCatchup.protocolResolver != null &&
        await ConsentCatchup.protocolResolver!(store) == CatchupProtocol.v3;
  }

  auth.UnitAuthSession session(SliceContext c, UnitFence f) {
    final s = c.authSession;
    if (s == null ||
        !identical(s, auth.UnitAuthSession.current) ||
        !identical(c.auth, s.ticket) ||
        s.execution.identity.handle != f.handle ||
        s.ticket.dbUuid != f.dbUuid) {
      auth.AuthSqlInvocation.deny(
        const auth.AuthStale('unit_execution_required'),
      );
    }
    authorizedV3StateRoot(
      database: store.db,
      ticket: s.ticket,
      write: s.write,
      scope: '__unit_binding',
    ); // metadata only; no SQL
    return s;
  }

  String scope(auth.AuthTicket t) => v3StateScope(
    owner: t.ownerId,
    dataset: t.scope['dataset'],
    local: t.scope['local'] as String,
  );
  CatchupBinding binding(auth.AuthTicket t) => CatchupBinding(
    ownerId: t.ownerId,
    fingerprint: t.scope['fingerprint'] as String,
    dataset: t.scope['dataset'] as String,
    local: t.scope['local'] as String,
    connection: t.scope['connection'] as String,
    epoch: t.scope['epoch'] as int,
    grant: t.scope['grant'] as String,
  );
  Future<bool> current(
    SliceContext c,
    UnitFence f,
    auth.UnitAuthSession s,
  ) async {
    final control = c.executor?.control;
    if (control is! CampaignControlClient) {
      throw const auth.AuthUnavailable('native_status_unavailable');
    }
    if (!UnitDomainGuard(s, f).isExecutionActive ||
        (await control.heartbeat(f.handle)).code != 'Running') {
      return false;
    }
    final identity = await io.identity();
    if (identity?.owner != s.ticket.ownerId ||
        identity?.loginInstance != s.ticket.loginInstance) {
      return false;
    }
    if (await store.meta('db_incarnation') != s.ticket.dbUuid) return false;
    final live = await authScope(c);
    return live.length == s.ticket.scope.length &&
        live.entries.every((e) => s.ticket.scope[e.key] == e.value);
  }

  Future<List<CampaignRunRecord>> runs(auth.AuthTicket t) =>
      CampaignStore(store.db).listScopeRuns(
        t.ownerId,
        t.scope['dataset'] as String,
        t.scope['local'] as String,
      );

  @override
  Future<UnitRunResult> run(
    SliceContext c,
    UnitFence f,
    List<Future<Object?>> children,
  ) async {
    final s = session(c, f);
    final guard = UnitDomainGuard(s, f);
    final campaign = CampaignStore(store.db, writeRunner: s.write);
    if (name == 'U-G') {
      final gc = SliceUnitRegistry.collector(
        store: campaign,
        writeRunner: s.write,
        guard: guard,
      );
      await gc.initialize();
      // Once per actual connection. A unit/driver/capture is not a DB reopen.
      if (_reopened[store.db] != true) {
        await gc.recordReopen();
        _reopened[store.db] = true;
      }
      final out = await gc.gcStep();
      return UnitRunResult(
        out.recorded + out.deleted > 0
            ? UnitResultKind.progress
            : UnitResultKind.noProgress,
      );
    }
    Future<bool> live() => current(c, f, s);
    if (name == 'U-C.local' || name == 'U-C.recv') {
      final client = io.openClient();
      try {
        final config = CommunityAuthConfig.fromEnvironment;
        final coord = ChallengeCoordinator(
          db: store.db,
          writeRunner: s.write,
          scope: scope(s.ticket),
          workerOwner: f.handle,
          state: authorizedV3StateRoot(
            database: store.db,
            ticket: s.ticket,
            write: s.write,
            scope: scope(s.ticket),
          ),
          transport: ChallengeHttpTransport(
            origin: config.supabaseUrl,
            publicKey: config.publishableKey,
            client: client,
            token: io.token,
            identity: () async {
              if (!await live()) return null;
              final id = await io.identity();
              return id == null
                  ? null
                  : (owner: id.owner, loginEpoch: id.loginInstance);
            },
          ),
          join: V3ChallengeJoin(
            owner: s.ticket.ownerId,
            liveContext: store.activeContext,
          ),
          currentAccount: () async => (await io.identity())?.owner,
          appVersion: '2.7.0',
        );
        if (name == 'U-C.recv') {
          final result = await coord.runDue(fence: live);
          return UnitRunResult(
            result.handled > 0
                ? UnitResultKind.progress
                : UnitResultKind.noProgress,
          );
        }
        final result = await coord.sweep(fence: live);
        return UnitRunResult(
          result.processed > 0
              ? UnitResultKind.progress
              : UnitResultKind.noProgress,
        );
      } finally {
        client.close();
      }
    }
    await campaign.init();
    if (name == 'U-N') {
      final directive = await ConsentCatchup.directiveProvider?.call(store);
      if (directive == null) {
        return const UnitRunResult(UnitResultKind.waitExternal);
      }
      final key = directive.key;
      final b = binding(s.ticket);
      if (key.accountId != b.ownerId ||
          key.datasetKey != b.dataset ||
          key.localDatasetId != b.local) {
        throw const StopOrLostScope('stale_auth');
      }
      await campaign.observeSignal(
        key,
        now: now(c),
        binding: b.campaignBinding,
      );
      final row = (await campaign.loadRun(key))!;
      final start = row.createdAt.add(campaignStartDelay(key));
      if (now(c).isBefore(start)) {
        return const UnitRunResult(UnitResultKind.waitExternal);
      }
      final board = await CampaignBoardBuilder(
        db: store.db,
        campaign: campaign,
        loadRaw: io.loadRaw,
      ).items(key, b);
      final client = io.openClient();
      try {
        final api = io.api(client, live);
        IssuedUploadSession? issued;
        final result = await runCampaignLane(
          store: store,
          writeRunner: s.write,
          key: key,
          status: directive.status,
          liveAdvertisement: directive.advertisement,
          isStaging: directive.isStaging,
          listItems: () => board,
          now: now(c),
          sessionFactory: () async => issued = await io.issue(
            store: store,
            unit: s,
            key: key,
            context: (await store.activeContext())!,
            client: client,
            api: api,
            current: live,
          ),
          loadRaw: io.loadRaw,
          sign: io.sign,
          sequenceAllocator: () => io.sequence(issued!.sessionId),
          sessionOwner: () async => (await io.identity())?.owner,
          sessionLoginEpoch: () async => (await io.identity())?.loginInstance,
          httpClient: client,
          token: io.token,
          current: live,
        );
        if (result.decision == CampaignSendDecision.stoppedStaleScope) {
          throw const StopOrLostScope();
        }
        return UnitRunResult(
          result.committed || result.pagesSent > 0
              ? UnitResultKind.progress
              : UnitResultKind.noProgress,
        );
      } finally {
        client.close();
      }
    }
    await s.write<void>((tx, wc) => RecStore.init(tx));
    // U-R is independent of a live/null/paused campaign advertisement (D54).
    // Pin the stored attempt and its W4 run id before claiming its two leases.
    for (final row in await runs(s.ticket)) {
      final attempt = await readAttemptSnapshot(campaign, row.key, store.db);
      if (attempt == null ||
          attempt.terminal ||
          !attempt.openMatchesRun ||
          !attempt.committed ||
          attempt.fix == null) {
        continue;
      }
      final b = binding(s.ticket);
      if (!sameCampaignBinding(
        attempt.openAttempt!.binding,
        b.campaignBinding,
      )) {
        continue;
      }
      final runId = row.checkpoint['run_id'];
      if (runId is! String || runId.isEmpty) continue;
      final due = await nextReconcileDue(
        campaign,
        row.key,
        now: now(c),
        uploadPause: false,
      );
      if (due is! RunnableAt || due.at.isAfter(now(c))) continue;
      final token = 'reconcile:${newUuidV4()}';
      if (!await campaign.acquireLease(
        row.key,
        token,
        const Duration(minutes: 2),
        now: now(c),
      )) {
        continue;
      }
      var uploadHeld = false;
      try {
        try {
          uploadHeld = await s.write(
            (tx, wc) => store.acquireLease(
              'upload',
              'campaign:$token',
              const Duration(minutes: 2),
              executor: tx,
            ),
          );
        } on auth.AuthBusinessWriteDeclined {
          uploadHeld = false;
        }
        if (!uploadHeld) continue;
        final snapshot = UploadRunSnapshot(
          runId: runId,
          owner: b.ownerId,
          datasetKey: b.dataset,
          localDatasetId: b.local,
          campaignGeneration: row.key.generation,
          connectionId: b.connection,
          consentGrantId: b.grant,
          writerEpoch: b.epoch,
          contributorFingerprint: b.fingerprint,
        );
        final client = io.openClient();
        try {
          final api = io.api(client, live);
          IssuedUploadSession? issued;
          final result = await runReconcileStep(
            store: store,
            writeRunner: s.write,
            key: row.key,
            expectedAttemptSeq: row.attemptSeq,
            leaseToken: token,
            runId: runId,
            uploadPause: await UploadPause.isPaused(store),
            guard: guard,
            current: live,
            scopeFence: unitReconcileScope(
              session: s,
              snapshot: snapshot,
              key: row.key,
              leaseToken: token,
            ),
            sessionFactory: () async => issued = await io.issue(
              store: store,
              unit: s,
              key: row.key,
              context: (await store.activeContext())!,
              client: client,
              api: api,
              current: live,
            ),
            sign: io.sign,
            sequenceAllocator: () => io.sequence(issued!.sessionId),
            api: api,
          );
          if (result is StepFenced ||
              result is StepLostScope ||
              result is StepLostOwner) {
            throw const StopOrLostScope();
          }
          return UnitRunResult(
            result is StepProgress || result is StepSettled
                ? UnitResultKind.progress
                : UnitResultKind.waitExternal,
          );
        } finally {
          client.close();
        }
      } finally {
        try {
          await campaign.releaseLease(row.key, token, now: now(c));
        } finally {
          if (uploadHeld) {
            await s.write<void>(
              (tx, wc) => store.releaseLease('upload', 'campaign:$token', tx),
            );
          }
        }
      }
    }
    return const UnitRunResult(UnitResultKind.noProgress);
  }

  @override
  Future<OwnerDue> due(SliceContext c) async {
    final t = c.auth;
    if (t == null) return const OwnerDue.noWake();
    OwnerDue mapped(Due d) => d is RunnableAt
        ? OwnerDue.runnableAt(d.at.millisecondsSinceEpoch)
        : const OwnerDue.noWake();
    try {
      final campaign = CampaignStore(
        store.db,
      ); // reader only, no runner/capture
      if (name == 'U-G') return mapped(await nextGcDue(campaign, now: now(c)));
      if (name == 'U-C.recv' || name == 'U-C.local') {
        final gate = ChallengeStorageGate.forDb(store.db);
        final floor = gate.activeNotBefore(now(c));
        if (floor != null) {
          return OwnerDue.runnableAt(floor.millisecondsSinceEpoch);
        }
        if (name == 'U-C.recv') {
          final due = await ChallengeStore(
            store.db,
            scope(t),
          ).nextReceivedDue(now(c));
          return due == null
              ? const OwnerDue.noWake()
              : OwnerDue.runnableAt(due.millisecondsSinceEpoch);
        }
        // Owner's read-only due applies responsePending and StorageGate floors.
        final recovery = ChallengeCoordinator(
          db: store.db,
          writeRunner: <T>(action) =>
              Future<T>.error(const auth.AuthStale('due_read_only')),
          scope: scope(t),
          workerOwner: 'due-read-only',
          state: SqlV3State.readOnly(store.db, scope(t)),
          transport: _NoDueTransport(),
          join: V3ChallengeJoin(
            owner: t.ownerId,
            liveContext: store.activeContext,
          ),
          currentAccount: () async => t.ownerId,
          appVersion: '2.7.0',
        );
        final due = await recovery.recovery.recoveryDue();
        return due == null
            ? const OwnerDue.noWake()
            : OwnerDue.runnableAt(due.millisecondsSinceEpoch);
      }
      final directive = name == 'U-N'
          ? await ConsentCatchup.directiveProvider?.call(store)
          : null;
      if (name == 'U-N' &&
          (directive == null ||
              CampaignCoordinator.evaluateCampaignStatus(directive.status) !=
                  'allowed')) {
        return const OwnerDue.noWake();
      }
      int? earliest;
      for (final row in await runs(t)) {
        if (name == 'U-R') {
          final d = await nextReconcileDue(
            campaign,
            row.key,
            now: now(c),
            uploadPause: false,
          );
          if (d is RunnableAt &&
              (earliest == null || d.at.millisecondsSinceEpoch < earliest)) {
            earliest = d.at.millisecondsSinceEpoch;
          }
        } else if (row.key.stableId == directive?.key.stableId &&
            row.state != CampaignStates.complete &&
            row.state != CampaignStates.superseded &&
            row.checkpoint['commit_acked'] != true) {
          var due = row.createdAt.add(campaignStartDelay(row.key));
          for (final floor in [row.nextRetryAt, row.leaseUntil]) {
            if (floor != null && floor.isAfter(due)) due = floor;
          }
          if (earliest == null || due.millisecondsSinceEpoch < earliest) {
            earliest = due.millisecondsSinceEpoch;
          }
        }
      }
      return earliest == null
          ? const OwnerDue.noWake()
          : OwnerDue.runnableAt(earliest);
    } on DatabaseException {
      rethrow;
    }
  }
}

// Deliberately has no network behavior and never appears in a body.
class _NoDueTransport implements ChallengeTransport {
  @override
  Future<ReceivedOutcome> sendReceived(ChallengeJob job, String requestId) =>
      Future.error(StateError('due_read_only'));
}
