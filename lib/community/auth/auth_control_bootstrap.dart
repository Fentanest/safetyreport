import 'dart:async';
import 'package:flutter/foundation.dart' show visibleForTesting;
// Common auth bootstrap. A DB is opened only by the original fresh grant;
// failed/uncertain requests and their end obligations retain one typed intent.
import '../community_store.dart';
import 'bootstrap_availability_wait.dart';
import 'bootstrap_first_bind.dart';
import '../campaign/control/creation_activation.dart'
    show CreationActivationRefused;
import 'bootstrap_io_scope.dart';
import '../diagnostics/runtime_diagnostics.dart';
import '../campaign/control/control_channel.dart';
import '../campaign/control/control_v2_transport.dart';
import '../campaign/control/ownership.dart';
import '../campaign/control/legacy_adoption_gateway.dart' show OwnerLegacyIntakeSource;

enum ControlBootstrapStatus { ran, waiting, unavailable }

/// The one failure code of a bootstrap (diagnostics and result use the same value). A CREATION-SCOPE §4 refusal
/// (no binding was made, no verify was sent) already carries its typed reason (creation_*, activation_*, native_*)
/// and is passed through unchanged.
String bootstrapFailureCode(Object error) => switch (error) {
  ControlError() => error.code,
  CreationActivationRefused() => error.reason,
  _ => 'bootstrap_failed',
};

class ControlBootstrapResult {
  ControlBootstrapResult(this.status, this.reason, this.trace);
  final ControlBootstrapStatus status;
  final String reason;
  final List<String> trace;
  WorkerCompletionProof? completion;

  /// The original `beginBootstrap` answered Busy (another engine's capability still holds the row) and the
  /// operation's own cleanup finished. Only this outcome waits for availability (ENGINE-ORPHAN 4.1).
  bool busy = false;
}

class AuthControlBootstrap {
  AuthControlBootstrap({
    required this.client,
    required this.bootstrapDb,
    required this.newId,
    OwnershipBroker? broker,
    required this.firstBind,
    this.consumerOwner,
  }) : broker = broker ?? client.broker;

  /// D221 (RECOVERY-PLAN v2 §1.2-5, Sol §5.1): the consumer of this bootstrap's capability. Only the
  /// control-only recovery continuation passes it — native's recovery consumer, which ControlRecoveryGate
  /// requires for beginBootstrap/bootstrapDbVerified/bootstrapActualEnd. Null (every other caller): a fresh
  /// nonce per run, as before.
  final String? consumerOwner;

  /// CREATION-SCOPE §4 (D253): the first native bind goes through [ActivationFirstBind] only.
  final BootstrapFirstBind firstBind;
  final CampaignControlClient client;
  final Future<String> Function()? bootstrapDb;
  final String Function() newId;
  final OwnershipBroker broker;

  /// ENGINE-ORPHAN 4.1 (D236 forced shutdown): when the original preparation is Busy because a lost
  /// engine's bootstrap still drains, wait for native's wake-only `awaitBootstrapAvailability` and retry
  /// the ORIGINAL preparation once. The wait runs OUTSIDE owned work (W1: it never holds owned
  /// disposal), authorizes nothing and polls nothing; native wakes it when the observed row is removed.
  /// If B's own session ends first (W2) the wait ends and the original Busy outcome is returned.
  Future<ControlBootstrapResult> run({
    WorkerSession? session,
    bool endCapabilityOnFailure = false,
  }) async {
    Future<ControlBootstrapResult> once() => broker.runOwnedSource(
      () => _run(
        session: session,
        endCapabilityOnFailure: endCapabilityOnFailure,
      ),
    );
    final first = await once();
    if (!first.busy) return first;
    final wait = (debugWaitFactory ?? BootstrapAvailabilityWait.new)(
      (waiterId, generation) => client.transport.awaitBootstrapAvailability(
        waiterId: waiterId,
        generation: generation,
      ),
    );
    try {
      await wait.wait(
        waiterId: newId(),
        generation: BootstrapAvailabilityWait.nextGeneration(),
      );
    } on BootstrapAvailabilityEnded {
      return first;
    }
    return once();
  }

  /// Test seam for delivery-attempt timing only; production uses [BootstrapAvailabilityWait] defaults.
  @visibleForTesting
  static BootstrapAvailabilityWait Function(BootstrapAvailabilitySend send)?
  debugWaitFactory;
  Future<ControlBootstrapResult> _run({
    WorkerSession? session,
    bool endCapabilityOnFailure = false,
  }) async {
    final open = bootstrapDb;
    if (open == null) {
      return ControlBootstrapResult(
        ControlBootstrapStatus.waiting,
        'bootstrap_unavailable',
        [],
      );
    }
    final op = broker.beginBootstrapScope();
    if (op == null) {
      return ControlBootstrapResult(
        ControlBootstrapStatus.waiting,
        'bootstrap_observed',
        [],
      );
    }
    final consumer = consumerOwner ?? controlV2NewNonce();
    op.consumerOwner = consumer;
    RuntimeDiagnostics.emit(RuntimeDiagEvent.bootstrap, RuntimeDiagStage.start);
    String? capability;
    ControlRequestIntent? endIntent;
    var fresh = false, abandoned = false, verified = false;
    Future<void>? registered;
    Completer<void>? io;
    Future<void> settleIo() async {
      if (io != null && !io!.isCompleted) io!.complete();
      await registered;
    }

    Future<bool> cleanup() async {
      if (op.closed) return true;
      if (op.pendingWork != 0) return false;
      // Resolve the original allocation/verification and their ACK before
      // classifying no-capability. Lost replies never prove allocation absence.
      final allocation = op.allocationIntent;
      if (allocation != null && !allocation.retired) {
        await client.execute(allocation);
      }
      final verifying = op.closeIntent;
      if (verifying != null &&
          !identical(verifying, endIntent) &&
          !verifying.retired) {
        await client.execute(verifying);
      }
      if (capability == null || verified) {
        broker.endBootstrapScope(op);
        return true;
      }
      endIntent ??= client.request(
        method: 'bootstrapActualEnd',
        payload: {'capability': capability},
        consumerOwner: consumer,
        onCancelled: (_) =>
            broker.markCleanupPending(op, 'bootstrap_end_cancelled'),
        consume: (_, reply) {
          if (reply.code == 'Ended') op.terminalConfirmed = true;
          return reply.code == 'Ended'
              ? ControlConsumption.cleanupConfirmed
              : ControlConsumption.observed;
        },
      );
      op.closeIntent = endIntent;
      try {
        final reply = await client.execute(endIntent!);
        if (reply.code != 'Ended') return false;
        broker.endBootstrapScope(op);
        return true;
      } catch (error) {
        broker.markCleanupPending(op, error);
        rethrow;
      }
    }

    op.cleanup = cleanup;
    ControlBootstrapResult result(
      ControlBootstrapStatus status,
      String reason,
    ) {
      final value = ControlBootstrapResult(status, reason, []);
      if (session != null) value.completion = broker.completionProof(session);
      return value;
    }

    try {
      final initial = await client.status();
      if (initial.code == 'Ready' && initial.data['boundDbUuid'] != null) {
        session?.bootstrapEmptyScope = true;
        broker.endBootstrapScope(op);
        return result(ControlBootstrapStatus.waiting, 'bootstrap_no_grant');
      }
      final begin = client.request(
        method: 'beginBootstrap',
        payload: {},
        consumerOwner: consumer,
        onCancelled: (_) {
          abandoned = true;
          broker.trySuppress(op);
        },
        consume: (request, reply) {
          op.allocationIntent = request;
          if (reply.code != 'Granted') return ControlConsumption.observed;
          capability = reply.data['capability'] as String;
          if (reply.grant &&
              !reply.replayed &&
              !abandoned &&
              !op.admissionsSealed &&
              !broker.admissionsSealed) {
            fresh = true;
            io = Completer<void>();
            op.actual = io!.future;
            registered = broker.runWork<void>(op, () => io!.future);
          } else {
            broker.trySuppress(op);
          }
          if (abandoned) {
            broker.markCleanupPending(op, 'bootstrap_reply_unconfirmed');
          }
          return ControlConsumption.bootstrapOwned;
        },
      );
      op.allocationIntent = begin;
      final granted = await client.execute(begin);
      if (!fresh || !broker.tryStart(op)) {
        broker.trySuppress(op);
        await settleIo();
        session?.bootstrapEmptyScope = true;
        if (!await cleanup()) {
          return result(ControlBootstrapStatus.unavailable, 'cleanup_pending');
        }
        return result(
          ControlBootstrapStatus.waiting,
          granted.code == 'Busy' ? 'bootstrap_no_grant' : 'bootstrap_observed',
        )..busy = granted.code == 'Busy';
      }
      session?.bootstrapIoStarted = true;
      late String uuid;
      try {
        // ENGINE-ORPHAN 3.2: the whole bootstrap I/O is ONE native-admitted activity fenced by
        // this original capability; it is registered before the first open and ends at raw join.
        uuid = await broker.runRelatedActual(
          () => BootstrapIoScope.run<String>(capability!, open),
        );
        RuntimeDiagnostics.emit(
          RuntimeDiagEvent.bootstrap,
          RuntimeDiagStage.observed,
          code: 'db_local_verified',
          db: uuid,
        );
      } finally {
        await settleIo();
        session?.bootstrapIoEnded = true;
      }
      final confirm = client.request(
        method: 'bootstrapDbVerified',
        payload: {'capability': capability, 'dbUuid': uuid},
        consumerOwner: consumer,
        onCancelled: (_) =>
            broker.markCleanupPending(op, 'bootstrap_verify_cancelled'),
        consume: (_, reply) {
          if (reply.code == 'Ready') verified = true;
          return ControlConsumption.cleanupConfirmed;
        },
      );
      // The verify intent becomes this operation's close intent only when it is actually sent. A first bind that
      // refuses before verifying (CREATION-SCOPE §4, D253) must leave nothing for cleanup to "resolve": otherwise
      // cleanup would execute this never-sent verify and bind native to a D the first bind refused.
      final confirmed = await firstBind.bind(
        capability: capability!,
        dbUuid: uuid,
        nativeStatus: () => client.transport.status(),
        verify: () {
          op.closeIntent = confirm;
          return client.execute(confirm);
        },
      );
      if (confirmed.code != 'Ready') {
        broker.markCleanupPending(op, 'bootstrap_not_verified');
        return result(ControlBootstrapStatus.waiting, 'Recovering');
      }
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.bootstrap,
        RuntimeDiagStage.observed,
        code: confirmed.code,
        db: uuid,
      );
      final live = await client.status();
      if (live.code != 'Ready' || live.data['boundDbUuid'] != uuid) {
        throw ControlError('Stale', 'bootstrap_db_changed');
      }
      broker.endBootstrapScope(op);
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.bootstrap,
        RuntimeDiagStage.result,
        code: 'BootstrapReady',
        db: uuid,
      );
      return result(ControlBootstrapStatus.ran, 'BootstrapReady');
    } catch (error) {
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.bootstrap,
        RuntimeDiagStage.error,
        code: bootstrapFailureCode(error),
        error: error,
      );
      abandoned = true;
      await settleIo();
      session?.bootstrapIoEnded = true;
      // No response is not proof that native never allocated. Keep the original
      // request/consumer registered and let the next entrance resolve it.
      if (capability == null && op.allocationIntent?.cancelled == true) {
        broker.endBootstrapScope(op);
        if (error is ControlError && error.code == 'InvalidTransition') {
          final live = await client.status();
          if (live.code == 'Ready' && live.data['boundDbUuid'] != null) {
            return result(
              ControlBootstrapStatus.waiting,
              'bootstrap_ready_observed',
            );
          }
        }
        return result(
          ControlBootstrapStatus.unavailable,
          error is ControlError ? error.code : 'bootstrap_failed',
        );
      }
      if (capability == null &&
          op.allocationIntent != null &&
          !op.allocationIntent!.retired) {
        broker.markCleanupPending(op, error);
        return result(ControlBootstrapStatus.unavailable, 'cleanup_pending');
      }
      if (capability != null && !verified && endCapabilityOnFailure) {
        try {
          if (!await cleanup()) {
            return result(
              ControlBootstrapStatus.unavailable,
              'cleanup_pending',
            );
          }
        } catch (_) {
          return result(ControlBootstrapStatus.unavailable, 'cleanup_pending');
        }
      } else if (verified || capability == null) {
        broker.endBootstrapScope(op);
      } else {
        broker.markCleanupPending(op, error);
      }
      return result(
        ControlBootstrapStatus.unavailable,
        bootstrapFailureCode(error),
      );
    }
  }
}

class AuthControlWiring {
  static ControlInvoker? invoker;

  /// Test seam (same role as [invoker]): OWNER's legacy intake reader with explicit paths. Production reads the
  /// app's own paths ([OwnerLegacyIntakeReader] defaults).
  static OwnerLegacyIntakeSource? legacyOwnerIntake;
  static Future<String> ensureDbIncarnation(CommunityStore store) =>
      store.transaction((tx) async {
        final current = await store.meta('db_incarnation', tx);
        if (current != null && current.isNotEmpty) return current;
        final id = newUuidV4();
        await store.setMeta('db_incarnation', id, tx);
        return id;
      });
  static Future<String?> readDbIncarnation(CommunityStore store) =>
      store.transaction((tx) async {
        final current = await store.meta('db_incarnation', tx);
        return current == null || current.isEmpty ? null : current;
      });
}
