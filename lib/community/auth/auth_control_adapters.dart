import '../reconfirmation/reconfirmation_execution.dart';
import 'dart:convert';
// Common auth adapters. Product campaign/challenge scheduling is not installed.
import 'dart:async';
import 'package:flutter/services.dart' show MissingPluginException;
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart' show getDatabasesPath;
import '../community_store.dart';
import '../campaign/control/control_channel.dart';
import '../campaign/control/control_executor.dart';
import '../campaign/control/control_v2_transport.dart';
import '../campaign/control/ownership.dart';
import 'auth_commit_fence.dart';
import 'auth_control_bootstrap.dart';
import 'auth_control_sharing.dart';
import 'recovery/control_recovery_source.dart';
import 'bootstrap_first_bind.dart';
import '../creation_activation_port.dart';
import '../creation_identity_reader.dart';
import '../campaign/control/d370_alias_evidence.dart';
import '../campaign/control/legacy_adoption.dart';
import '../../services/transfer_owner_facts.dart';
import '../campaign/control/control_recovery_types.dart';
import '../campaign/control/control_v2_codec.dart' show ControlV2ProtocolError;
import '../campaign/control/legacy_adoption_gateway.dart';
import '../campaign/control/legacy_adoption_intake.dart';
import '../campaign/control/legacy_adoption_store.dart';
import '../../services/runner_legacy_transfer_evidence.dart';
import '../diagnostics/runtime_diagnostics.dart';

Future<ControlReply> _original(
  CampaignControlClient client,
  ControlRequestIntent intent,
) async {
  Object? failure;
  for (var n = 0; n < 3; n++) {
    try {
      return await client.execute(intent);
    } catch (error) {
      failure = error;
      if (intent.retired) rethrow;
    }
  }
  throw failure!;
}

Future<T> _runOriginalActual<T>(
  OwnershipBroker broker,
  OperationRecord op,
  Future<T> Function() start,
) {
  final actual = Completer<void>();
  op.actual = actual.future;
  return broker.runWork(op, start).whenComplete(() => actual.complete());
}

class M1fAuthWritePort implements AuthNativeWritePort {
  M1fAuthWritePort({
    required this.client,
    required this.broker,
    required this.identity,
    required this.parent,
    this.readOnly = false,
  });
  final CampaignControlClient client;
  final OwnershipBroker broker;

  /// D221 Sol §5.1: the recovery preparation port reads D/auth only; it never opens a business write (native's
  /// ControlRecoveryGate refuses beginWrite as well).
  final bool readOnly;
  final OperationRecord parent;
  final Set<OperationRecord> _entryGrants = {};
  AuthDbObservation? _dbObservation;
  ControlRequestIntent? _dbObservationIntent;
  bool _dbObservationConfirmed = false;
  @override
  final AuthExecutionIdentity identity;

  @override
  Future<void> observeDbIdentity(AuthDbObservation observation) async {
    AuthCommitFence.requireOutsideSql();
    if (!observation.belongsTo(this)) {
      throw const AuthFenceWait('foreign_db_observation');
    }
    final old = _dbObservation;
    if (old != null &&
        (old.expectedDbUuid != observation.expectedDbUuid ||
            old.observedDbUuid != observation.observedDbUuid)) {
      throw const AuthFenceWait('db_observation_changed');
    }
    if (old == null) {
      _dbObservation = observation;
      final previous = parent.beforeClose;
      parent.beforeClose = () async {
        await previous?.call();
        await _notifyOriginalDbObservation();
      };
    }
    await _notifyOriginalDbObservation();
  }

  Future<void> _notifyOriginalDbObservation() async {
    if (_dbObservationConfirmed) return;
    final permit = broker.originalDbObservation(parent, _dbObservation!);
    _dbObservationIntent ??= client.transport.originalDbObservationIntent(
      permit,
      consume: (_, reply) => ControlConsumption.metadataRegistered,
    );
    final reply = await _original(client, _dbObservationIntent!);
    if (!const ['Stopped', 'Fenced', 'Revoking'].contains(reply.code)) {
      throw const AuthFenceWait('db_observation_unconfirmed');
    }
    _dbObservationConfirmed = true;
  }

  @override
  Future<AuthPermitReservation> beginWrite() async {
    if (readOnly) throw const AuthFenceWait('recovery_read_only');
    if (!parent.isOwner ||
        parent.consumerOwner == null ||
        parent.admissionsSealed) {
      throw const AuthFenceWait('write_parent_not_owned');
    }
    OperationRecord? owner;
    AuthPermitReservation? originalReservation;
    var abandoned = false;
    final request = client.request(
      method: 'beginWrite',
      payload: {'handle': identity.handle, 'dbUuid': identity.dbUuid},
      consumerOwner: parent.consumerOwner!,
      onCancelled: (_) {
        abandoned = true;
        if (owner != null) broker.markCleanupPending(owner!, 'write_cancelled');
      },
      consume: (intent, reply) {
        if (reply.code != 'Granted') return ControlConsumption.observed;
        owner ??= broker.adoptReservation(
          reply.data['permitId'] as String,
          identity.dbUuid,
          OpKind.write,
          parent: parent,
          consumerOwner: parent.consumerOwner,
        );
        final op = owner;
        if (op == null) throw const AuthFenceWait('permit_allocation_observed');
        op.allocationIntent = intent;
        originalReservation ??= AuthPermitReservation(
          permitId: op.resourceId!,
          execution: identity,
          granted: !reply.replayed && !abandoned,
          replayed: reply.replayed,
        );
        op.cleanup = () => _close(op);
        if (abandoned) {
          broker.markCleanupPending(op, 'write_allocation_unconfirmed');
        }
        return ControlConsumption.reservationOwned;
      },
    );
    try {
      final reply = await _original(client, request);
      final op = owner;
      if (op == null) {
        return AuthPermitReservation(
          permitId: '',
          execution: identity,
          granted: false,
          replayed: reply.replayed,
        );
      }
      final captured = originalReservation!;
      if (!captured.granted) {
        // A first delivery after lost execute is replay-only. ACK replay after a
        // consumed fresh delivery cannot replace that original source result.
        broker.sealUnusedReservation(op);
        if (!await _close(op)) {
          throw const AuthFenceWait('permit_abandon_pending');
        }
      }
      return captured;
    } catch (error) {
      abandoned = true;
      if (owner != null) broker.markCleanupPending(owner!, error);
      rethrow;
    }
  }

  @override
  Future<AuthPermitEntry> enterWrite(String permitId) async {
    final op = broker.active(permitId);
    if (op == null ||
        op.kind != OpKind.write ||
        !identical(op.parent, parent) ||
        op.consumerOwner != parent.consumerOwner ||
        op.admissionsSealed) {
      throw const AuthFenceWait('permit_not_owned');
    }
    if (op.enterIntent != null) {
      return AuthPermitEntry(
        permitId: permitId,
        execution: identity,
        grant: AuthNativeGrant.observed,
        replayed: true,
      );
    }
    AuthPermitEntry? originalEntry;
    var abandoned = false;
    op.enterIntent = client.request(
      method: 'enterWrite',
      payload: {'permitId': permitId},
      consumerOwner: op.consumerOwner!,
      onCancelled: (_) {
        abandoned = true;
        broker.trySuppress(op);
        broker.markCleanupPending(op, 'write_enter_cancelled');
      },
      consume: (_, reply) {
        if (reply.code == 'InUse') {
          op.nativeEntered = true;
          if (reply.grant &&
              !reply.replayed &&
              !abandoned &&
              !op.admissionsSealed &&
              !broker.admissionsSealed) {
            originalEntry = AuthPermitEntry(
              permitId: permitId,
              execution: identity,
              grant: AuthNativeGrant.firstExecution,
              replayed: false,
            );
            _entryGrants.add(op);
            return ControlConsumption.freshEnterOwned;
          }
          if (op.startLatch == StartLatch.neverStarted) broker.trySuppress(op);
          return ControlConsumption.replaySuppressed;
        }
        if (reply.code == 'Closed') op.terminalConfirmed = true;
        return ControlConsumption.observed;
      },
    );
    try {
      final reply = await _original(client, op.enterIntent!);
      if (originalEntry == null) {
        if (reply.code == 'Closed') {
          broker.markClosed(op);
        } else if (op.nativeEntered && !await _close(op)) {
          throw const AuthFenceWait('permit_close_unconfirmed');
        }
      }
      return originalEntry ??
          AuthPermitEntry(
            permitId: permitId,
            execution: identity,
            grant: AuthNativeGrant.observed,
            replayed: reply.replayed,
          );
    } catch (error) {
      abandoned = true;
      broker.markCleanupPending(op, error);
      rethrow;
    }
  }

  @override
  Future<T> runActual<T>(String permitId, Future<T> Function() start) {
    final op = broker.active(permitId);
    if (op == null ||
        op.kind != OpKind.write ||
        !identical(op.parent, parent) ||
        !_entryGrants.remove(op) ||
        !broker.tryStart(op)) {
      throw const AuthFenceWait('permit_not_owned');
    }
    return _runOriginalActual(broker, op, start);
  }

  @override
  Future<void> actualTxnEnd(String permitId) async {
    final op = broker.active(permitId);
    if (op == null || !identical(op.parent, parent)) {
      throw const AuthFenceWait('permit_not_owned');
    }
    if (!await _close(op)) {
      throw const AuthFenceWait('permit_close_unconfirmed');
    }
  }

  Future<bool> _close(OperationRecord op) async {
    if (op.closed) return true;
    op.admissionsSealed = true;
    if (op.pendingWork != 0) return false;
    if (op.allocationIntent != null && !op.allocationIntent!.retired) {
      await _original(client, op.allocationIntent!);
    }
    _entryGrants.remove(op);
    // Resolve the SAME enter before deciding Granted vs InUse. No stronger
    // actual-end fallback is issued merely because an abandon failed.
    if (op.enterIntent != null && !op.enterIntent!.retired) {
      await _original(client, op.enterIntent!);
    }
    if (op.terminalConfirmed) {
      broker.markClosed(op);
      return true;
    }
    if (!op.nativeEntered &&
        op.enterIntent != null &&
        !op.enterIntent!.cancelled) {
      return false;
    }
    if (op.startLatch == StartLatch.neverStarted) {
      broker.sealUnusedReservation(op);
    }
    op.closeIntent ??= client.request(
      method: op.nativeEntered ? 'actualTxnEnd' : 'abandonWrite',
      payload: {'permitId': op.resourceId},
      consumerOwner: op.consumerOwner!,
      onCancelled: (_) =>
          broker.markCleanupPending(op, 'write_close_cancelled'),
      consume: (_, reply) {
        if (reply.code == 'Closed') op.terminalConfirmed = true;
        return reply.code == 'Closed'
            ? ControlConsumption.cleanupConfirmed
            : ControlConsumption.observed;
      },
    );
    try {
      final reply = await _original(client, op.closeIntent!);
      if (reply.code != 'Closed') return false;
      broker.markClosed(op);
      return true;
    } catch (error) {
      broker.markCleanupPending(op, error);
      rethrow;
    }
  }
}

class M1fAuthBusinessUnits implements AuthBusinessUnitProvider {
  M1fAuthBusinessUnits({
    required this.client,
    required this.newId,
    OwnershipBroker? broker,
  }) : broker = broker ?? client.broker,
       _preparation = false,
       _recoveryConsumer = null;
  M1fAuthBusinessUnits._preparation({
    required this.client,
    required this.newId,
    OwnershipBroker? broker,
  }) : broker = broker ?? client.broker,
       _preparation = true,
       _recoveryConsumer = null;

  /// D221 Sol §5.1: the original install preparation unit inside the recovery gate — the same U-C.local
  /// preparation, allocated for native's recovery consumer, with a read-only execution port.
  M1fAuthBusinessUnits._recoveryPreparation({
    required this.client,
    required this.newId,
    required String consumerOwner,
  }) : broker = client.broker,
       _preparation = true,
       _recoveryConsumer = consumerOwner;
  final CampaignControlClient client;
  final String Function() newId;
  final OwnershipBroker broker;
  final bool _preparation;
  final String? _recoveryConsumer;
  @override
  Future<T> withUnit<T>(
    String dbUuid,
    Future<T> Function(AuthExecutionContext) body,
  ) => withNamedUnit('U-C.local', dbUuid, body);

  Future<T> withNamedUnit<T>(
    String unit,
    String dbUuid,
    Future<T> Function(AuthExecutionContext) body,
  ) => RuntimeDiagnostics.scope(
    () => broker.runOwnedSource(() => _withNamedUnit(unit, dbUuid, body)),
    caller: 'auth_business',
  );
  Future<T> _withNamedUnit<T>(
    String unit,
    String dbUuid,
    Future<T> Function(AuthExecutionContext) body,
  ) async {
    try {
      if (_preparation) {
        await AuthControlSharing.requirePreparation(allowResetRetirement: true);
      } else {
        await AuthControlSharing.requireBusiness();
      }
    } on AuthFenceWait catch (error) {
      if (error.code == 'sharing_not_allowed') {
        RuntimeDiagnostics.emit(
          RuntimeDiagEvent.unit,
          RuntimeDiagStage.skipped,
          code: 'gate_closed',
          unit: unit,
        );
      }
      rethrow;
    }
    await broker.retryPendingCleanups();
    if (broker.pendingCleanups.isNotEmpty ||
        client.transport.pendingCount != 0) {
      throw const AuthFenceWait('control_cleanup_pending');
    }
    final live = await client.status();
    if (live.data['boundDbUuid'] != dbUuid) {
      throw const AuthFenceWait('db_replaced');
    }
    final executor = ControlExecutor(
      control: client,
      newRequestId: newId,
      broker: broker,
      consumerOwner: _recoveryConsumer,
    );
    final result = await executor.withDriver<T>(
      dbUuid: dbUuid,
      body: (driver, _) async {
        final child = await executor.withUnit<T>(
          unit: unit,
          dbUuid: dbUuid,
          scope: null,
          parent: driver.handle,
          body: (fence, children) async {
            final op = broker.active(fence.handle)!;
            final port = M1fAuthWritePort(
              client: client,
              broker: broker,
              parent: op,
              readOnly: _recoveryConsumer != null,
              identity: AuthExecutionIdentity(
                ledgerEpoch: client.ledgerEpoch!,
                processEpoch: client.processEpoch!,
                engineId: client.engineId!,
                handle: fence.handle,
                dbUuid: dbUuid,
              ),
            );
            return AuthExecutionContext.run(
              port,
              body,
              actualChildren: children,
            );
          },
        );
        if (!child.didRun) throw AuthFenceWait('unit_${child.grant}');
        return child.value as T;
      },
    );
    if (!result.didRun) throw AuthFenceWait('driver_${result.grant}');
    return result.value as T;
  }
}

class _BarrierOwner {
  _BarrierOwner(this.operation, this.ownerId, this.generation);
  final OperationRecord operation;
  final String ownerId;
  final int generation;
  ControlRequestIntent? release;
}

class M1fAuthProtection implements AuthTransitionProtectionPort {
  M1fAuthProtection({
    required this.client,
    OwnershipBroker? broker,
    this.ttlMs = 60000,
    this.drainTimeout = const Duration(seconds: 60),
    this.pollEvery = const Duration(milliseconds: 20),
    this.recoveryConsumer,
  }) : broker = broker ?? client.broker;
  final CampaignControlClient client;
  final OwnershipBroker broker;
  final int ttlMs;
  final Duration drainTimeout, pollEvery;

  /// D221 Sol §5.1: inside the recovery gate the original pending's protected entry is owned by native's
  /// recovery consumer (ControlRecoveryGate.checkTicket). Null (every ordinary use): the original auth
  /// operation UUID is the consumer, as before.
  final String? recoveryConsumer;
  final Map<String, _BarrierOwner> _barriers = {};
  final Set<OperationRecord> _entryGrants = {};
  @override
  Future<T> runOwnedSource<T>(Future<T> Function() body) =>
      broker.runIdentitySource(body);

  @override
  Future<AuthProtectedGrant> enterProtection(
    String dbUuid,
    AuthProtectionKind kind,
    String requestId,
  ) async {
    await AuthControlSharing.requirePreparation(allowResetRetirement: true);
    await broker.retryPendingCleanups();
    if (broker.pendingCleanups.isNotEmpty ||
        client.transport.pendingCount != 0) {
      throw const AuthFenceWait('control_cleanup_pending');
    }
    final status = await client.status();
    if (status.data['boundDbUuid'] != dbUuid) {
      throw const AuthFenceWait('db_replaced');
    }
    // This original auth operation UUID is a consumer, not a control sequence.
    final consumer = recoveryConsumer ?? requestId;
    final ownerId = 'auth-$requestId';
    _BarrierOwner? owned;
    var abandoned = false;
    final stop = client.request(
      method: 'acquireStop',
      payload: {'ownerId': ownerId, 'ttlMs': ttlMs},
      consumerOwner: consumer,
      onCancelled: (_) {
        abandoned = true;
      },
      consume: (intent, reply) {
        if (reply.code != 'Held') return ControlConsumption.observed;
        final id = reply.data['barrierId'] as String;
        final operation = broker.adoptReservation(
          id,
          dbUuid,
          OpKind.barrier,
          consumerOwner: consumer,
        );
        if (operation == null) throw const AuthFenceWait('barrier_observed');
        operation.allocationIntent = intent;
        owned = _BarrierOwner(
          operation,
          ownerId,
          reply.data['generation'] as int,
        );
        _barriers[id] = owned!;
        operation.cleanup = () => _release(owned!);
        if (abandoned) {
          broker.markCleanupPending(operation, 'barrier_reply_unconfirmed');
        }
        return ControlConsumption.reservationOwned;
      },
    );
    OperationRecord? permit;
    try {
      final held = await _original(client, stop);
      final barrier = owned;
      if (held.code != 'Held' || barrier == null) {
        throw AuthFenceWait('protection_${held.code}');
      }
      final deadline = DateTime.now().add(drainTimeout);
      var drain = 'Timeout';
      while (true) {
        final request = client.request(
          method: 'drain',
          payload: {
            'barrierId': barrier.operation.resourceId,
            'ownerId': ownerId,
            'generation': barrier.generation,
          },
          consumerOwner: consumer,
          onCancelled: (_) =>
              broker.markCleanupPending(barrier.operation, 'drain_cancelled'),
          consume: (_, _) => ControlConsumption.observed,
        );
        drain = (await _original(client, request)).code;
        if (drain != 'Timeout' || !DateTime.now().isBefore(deadline)) break;
        await Future<void>.delayed(pollEvery);
      }
      final allowed = kind == AuthProtectionKind.communityPrepare
          ? (drain == 'Drained' || drain == 'DrainedFenced')
          : drain == 'Drained';
      if (!allowed) throw AuthFenceWait('drain_$drain');
      final begin = client.request(
        method: 'beginProtected',
        payload: {
          'barrierId': barrier.operation.resourceId,
          'ownerId': ownerId,
          'generation': barrier.generation,
          'dbUuid': dbUuid,
          'kind': switch (kind) {
            AuthProtectionKind.communityPrepare => 'community_prepare',
            AuthProtectionKind.personalDestructive => 'personal_destructive',
            AuthProtectionKind.dbReset => 'db_reset',
          },
        },
        consumerOwner: consumer,
        onCancelled: (_) {
          abandoned = true;
          if (permit != null) {
            broker.markCleanupPending(permit!, 'protected_cancelled');
          }
        },
        consume: (intent, reply) {
          if (reply.code != 'Granted') return ControlConsumption.observed;
          permit ??= broker.adoptReservation(
            reply.data['permitId'] as String,
            dbUuid,
            OpKind.protected,
            parent: barrier.operation,
            consumerOwner: consumer,
          );
          final op = permit;
          if (op == null) throw const AuthFenceWait('protected_observed');
          op.allocationIntent = intent;
          op.cleanup = () => _closeProtected(op);
          if (abandoned) {
            broker.markCleanupPending(op, 'protected_reply_unconfirmed');
          }
          return ControlConsumption.reservationOwned;
        },
      );
      final allocated = await _original(client, begin);
      final op = permit;
      if (allocated.code != 'Granted' || op == null) {
        throw AuthFenceWait('protection_${allocated.code}');
      }
      AuthProtectedGrant? originalGrant;
      op.enterIntent = client.request(
        method: 'enterProtected',
        payload: {'permitId': op.resourceId},
        consumerOwner: consumer,
        onCancelled: (_) {
          abandoned = true;
          broker.trySuppress(op);
          broker.markCleanupPending(op, 'protected_enter_cancelled');
        },
        consume: (_, reply) {
          if (reply.code == 'InUse') {
            op.nativeEntered = true;
            if (reply.grant &&
                !reply.replayed &&
                !abandoned &&
                !op.admissionsSealed &&
                !broker.admissionsSealed) {
              originalGrant = AuthProtectedGrant(
                permitId: op.resourceId!,
                dbUuid: dbUuid,
                ledgerEpoch: client.ledgerEpoch!,
                processEpoch: client.processEpoch!,
                engineId: client.engineId!,
                barrierId: barrier.operation.resourceId!,
                ownerId: ownerId,
                barrierGeneration: barrier.generation,
                kind: kind,
                grant: AuthNativeGrant.firstExecution,
                drain: drain == 'Drained'
                    ? AuthDrainEvidence.drained
                    : AuthDrainEvidence.drainedFenced,
              );
              _entryGrants.add(op);
              return ControlConsumption.freshEnterOwned;
            }
            broker.trySuppress(op);
            return ControlConsumption.replaySuppressed;
          }
          if (reply.code == 'Closed') op.terminalConfirmed = true;
          return ControlConsumption.observed;
        },
      );
      final entered = await _original(client, op.enterIntent!);
      final captured = originalGrant;
      if (captured == null) throw AuthFenceWait('protected_${entered.code}');
      return captured;
    } catch (error) {
      abandoned = true;
      final op = permit;
      if (op != null) {
        try {
          if (!await _closeProtected(op)) broker.markCleanupPending(op, error);
        } catch (cleanup) {
          broker.markCleanupPending(op, cleanup);
        }
      }
      final barrier = owned;
      if (barrier != null) {
        try {
          if (!await _release(barrier)) {
            broker.markCleanupPending(barrier.operation, error);
          }
        } catch (cleanup) {
          broker.markCleanupPending(barrier.operation, cleanup);
        }
      }
      rethrow;
    }
  }

  @override
  Future<T> runActual<T>(AuthProtectedGrant grant, Future<T> Function() start) {
    final op = broker.active(grant.permitId);
    if (op == null ||
        op.kind != OpKind.protected ||
        !_entryGrants.remove(op) ||
        !broker.tryStart(op)) {
      throw const AuthFenceWait('protected_not_owned');
    }
    return _runOriginalActual(broker, op, start);
  }

  Future<bool> _closeProtected(OperationRecord op) async {
    if (op.closed) return true;
    op.admissionsSealed = true;
    if (op.pendingWork != 0) return false;
    if (op.allocationIntent != null && !op.allocationIntent!.retired) {
      await _original(client, op.allocationIntent!);
    }
    _entryGrants.remove(op);
    if (op.enterIntent != null && !op.enterIntent!.retired) {
      await _original(client, op.enterIntent!);
    }
    if (op.terminalConfirmed) {
      broker.markClosed(op);
      return true;
    }
    if (op.startLatch == StartLatch.neverStarted) {
      broker.sealUnusedReservation(op);
    }
    op.closeIntent ??= client.request(
      method: 'closeProtected',
      payload: {'permitId': op.resourceId},
      consumerOwner: op.consumerOwner!,
      onCancelled: (_) =>
          broker.markCleanupPending(op, 'protected_close_cancelled'),
      consume: (_, reply) {
        if (reply.code == 'Closed') op.terminalConfirmed = true;
        return reply.code == 'Closed'
            ? ControlConsumption.cleanupConfirmed
            : ControlConsumption.observed;
      },
    );
    try {
      final reply = await _original(client, op.closeIntent!);
      if (reply.code != 'Closed') return false;
      broker.markClosed(op);
      return true;
    } catch (error) {
      broker.markCleanupPending(op, error);
      rethrow;
    }
  }

  Future<bool> _release(_BarrierOwner barrier) async {
    final op = barrier.operation;
    if (op.closed) return true;
    op.admissionsSealed = true;
    if (!broker.actualChildrenClosed(op)) return false;
    if (barrier.release != null &&
        barrier.release!.retired &&
        !op.terminalConfirmed &&
        op.closeWorkVersion != op.workVersion) {
      barrier.release = null;
    }
    op.closeWorkVersion = op.workVersion;
    barrier.release ??= client.request(
      method: 'releaseStop',
      payload: {
        'barrierId': op.resourceId,
        'ownerId': barrier.ownerId,
        'generation': barrier.generation,
      },
      consumerOwner: op.consumerOwner!,
      onCancelled: (_) =>
          broker.markCleanupPending(op, 'barrier_release_cancelled'),
      consume: (_, reply) {
        if (reply.code == 'Released') op.terminalConfirmed = true;
        return reply.code == 'Released'
            ? ControlConsumption.cleanupConfirmed
            : ControlConsumption.observed;
      },
    );
    try {
      final reply = await _original(client, barrier.release!);
      if (reply.code != 'Released') return false;
      broker.markClosed(op);
      _barriers.remove(op.resourceId);
      return true;
    } catch (error) {
      broker.markCleanupPending(op, error);
      rethrow;
    }
  }

  @override
  Future<void> actualProtectedEnd(AuthProtectedGrant grant) async {
    final op = broker.active(grant.permitId);
    if (op == null || op.kind != OpKind.protected) {
      throw const AuthFenceWait('protected_not_owned');
    }
    if (!await _closeProtected(op)) {
      throw const AuthFenceWait('protected_close_pending');
    }
  }

  @override
  Future<void> releaseBarrier(AuthProtectedGrant grant) async {
    final owner = _barriers[grant.barrierId];
    if (owner == null ||
        owner.ownerId != grant.ownerId ||
        owner.generation != grant.barrierGeneration) {
      throw const AuthFenceWait('barrier_not_owned');
    }
    if (!await _release(owner)) {
      throw const AuthFenceWait('barrier_release_pending');
    }
  }
}

class AuthControlInstallationWait extends AuthFenceWait {
  const AuthControlInstallationWait(super.code, this.cause);
  final Object cause;
}

/// D221 §1.4: a control-only recovery that did not reach native approval. [cause] is the typed
/// [ControlRecoveryOutcome] (refused: the original records could not be verified — nothing was notified, the
/// original stays preserved and the candidate gated until the next actual restart; waiting: the original
/// obligation or native is not finished). Personal use is not affected by this wait.
final class ControlRecoveryInstallationWait
    extends AuthControlInstallationWait {
  ControlRecoveryInstallationWait(ControlRecoveryOutcome outcome)
    : super(switch (outcome) {
        ControlRecoveryRefused() => 'control_recovery_unverified',
        ControlRecoveryWaiting() => 'control_recovery_waiting',
        ControlRecoveryApproved() => throw ArgumentError.value(outcome),
      }, outcome);
  ControlRecoveryOutcome get outcome => cause as ControlRecoveryOutcome;
}

/// D221 §1.2-5 / Sol §5.1: the original obligation of a verified program, continued inside native's recovery
/// gate for native's recovery consumer (ControlRecoveryGate.checkTicket). bootstrap_only: the original
/// bootstrap of the bound D (beginBootstrap → bootstrapDbVerified(program D) → ActualEnd, first bind R1
/// ExistingVerified) unless native already reports it Ready for that D, then the read-only U-C.local
/// preparation unit that verifies D; auth_pending additionally finishes its original pending
/// ([_finishOriginalPending]). No new intent, write, signature, sequence or POST.
final class _ProductRecoveryContinuation
    implements ControlRecoveryContinuation {
  _ProductRecoveryContinuation(this._client, this._open);
  final CampaignControlClient _client;
  final Future<CommunityStore> Function() _open;

  @override
  Future<String?> resume({
    required RecoveryProgram program,
    required ControlRecoveryReply applied,
  }) async {
    final consumer = applied.recoveryConsumerOwner;
    if (consumer == null) {
      throw const ControlV2ProtocolError('recovery_consumer');
    }
    switch (program.kind) {
      case RecoveryProgramKind.bootstrapOnly:
      case RecoveryProgramKind.authPending:
        break;
      case RecoveryProgramKind.dbResetExisting:
        // No Dart workflow continues an original db reset (plan §6 U2): never guessed finished.
        return 'recovery_db_reset_unsupported';
    }
    final d = program.dbUuid;
    final before = await _client.status();
    if (before.code != 'Ready' || before.data['boundDbUuid'] != d) {
      final result = await AuthControlBootstrap(
        client: _client,
        newId: newUuidV4,
        consumerOwner: consumer,
        firstBind: _OpenedStoreFirstBind(_open),
        bootstrapDb: () async {
          final local = await AuthControlWiring.readDbIncarnation(
            await _open(),
          );
          // The verified original D only: a different or missing D is never minted or adopted here.
          if (local != d) throw const AuthFenceWait('db_unverified');
          return local!;
        },
      ).run(endCapabilityOnFailure: true);
      if (result.reason != 'BootstrapReady') {
        throw AuthFenceWait('bootstrap_${result.reason}');
      }
    }
    final bound = (await _client.status()).data['boundDbUuid'];
    if (bound != d) throw const AuthFenceWait('db_unverified');
    await M1fAuthBusinessUnits._recoveryPreparation(
      client: _client,
      newId: newUuidV4,
      consumerOwner: consumer,
    ).withUnit<void>(d, (execution) async {
      try {
        await AuthCommitFence(
          store: await _open(),
          dbUuid: d,
        ).verifyExecutionDb(execution);
      } on AuthDbObservedMismatch catch (error) {
        throw AuthControlInstallationWait('db_unverified', error);
      }
    });
    if (program.kind == RecoveryProgramKind.authPending) {
      return _finishOriginalPending(program, consumer);
    }
    return null;
  }

  /// auth_pending (case 49): the ORIGINAL pending of [program] — same op, target and generation, never a new
  /// transition — finished through the existing startup completion (`recoverAtStartup` →
  /// `finishObservedPending`, community_prepare under reset Ready) with the protected entry owned by the
  /// recovery consumer. A pending that legitimately waits (official scope, no verified preparation, no session
  /// reader) is a waiting reason, not a completion.
  Future<String?> _finishOriginalPending(
    RecoveryProgram program,
    String consumer,
  ) async {
    final store = await _open();
    final fence = AuthCommitFence(store: store, dbUuid: program.dbUuid);
    final row = await fence.readAuthority();
    if (row == null) throw const AuthFenceWait('recovery_pending_changed');
    if (row.phase != AuthPhase.transitioning) {
      // Re-entry after this same original op already finished: nothing left to run.
      final done = row.row['last_completed_descriptor'];
      if (row.row['last_completed_op_id'] == program.pendingOperationId &&
          row.row['last_completed_generation'] == program.authGeneration &&
          done is String &&
          controlRecoveryTargetDigest(done) == program.targetDigest) {
        return null;
      }
      throw const AuthFenceWait('recovery_pending_changed');
    }
    final descriptor = row.row['target_descriptor'];
    if (row.pendingOpId != program.pendingOperationId ||
        row.generation != program.authGeneration ||
        descriptor is! String ||
        controlRecoveryTargetDigest(descriptor) != program.targetDigest) {
      throw const AuthFenceWait('recovery_pending_changed');
    }
    final readSession = AuthProductLifecycle.recoverySessionReader;
    if (readSession == null) return 'recovery_auth_session_unavailable';
    final result = await ControllerSessionTransitions(
      AuthTransitionController(
        fence: fence,
        protection: M1fAuthProtection(
          client: _client,
          recoveryConsumer: consumer,
        ),
      ),
    ).recoverAtStartup(readSession: readSession);
    return result == AuthStartupRecovery.completed
        ? null
        : 'recovery_auth_pending_${result.name}';
  }
}

Future<void> _recoverControlOnly(
  CampaignControlClient client,
  ControlRecoveryReply observation,
  Future<CommunityStore> Function() open,
  String? creationScopeRoot,
) async {
  final continuation = _ProductRecoveryContinuation(client, open);
  final ControlRecoveryOutcome outcome;
  try {
    outcome = await ControlRecoverySource(
      transport: client.transport,
      communityPath: p.join(await getDatabasesPath(), communityStoreFileName),
      continuation: continuation,
      scopeRoot: creationScopeRoot,
    ).run(observation);
  } on ControlV2NativeError catch (error) {
    throw AuthControlInstallationWait('native_${error.code}', error);
  }
  if (outcome is! ControlRecoveryApproved) {
    throw ControlRecoveryInstallationWait(outcome);
  }
}

/// Installs no lifecycle or session-transition writer. Only the already-bound
/// database in this root may supply upload units.
Future<AuthBusinessUnitProvider> prepareBoundWorkerUnits({
  required CommunityStore store,
  required String dbUuid,
  required Future<void> Function() verifyCurrent,
}) async {
  final client = CampaignControlClient(
    AuthControlWiring.invoker ?? methodChannelInvoker(),
    newRequestId: newUuidV4,
  );
  final fence = AuthCommitFence(store: store, dbUuid: dbUuid);
  void requireReady(ControlReply status) {
    if (status.code != 'Ready') throw AuthFenceWait('native_${status.code}');
    if (status.data['boundDbUuid'] != dbUuid ||
        status.data['resetState'] != 'Ready') {
      throw const AuthFenceWait('db_unverified');
    }
  }

  try {
    final initial = await client.status();
    if (initial.code == 'Recovering' &&
        initial.data['boundDbUuid'] == dbUuid &&
        initial.data['resetState'] == 'Ready') {
      await _verifyWorkerColdBinding(client, fence, initial, verifyCurrent);
      requireReady(await client.status());
    } else {
      requireReady(initial);
    }
    await M1fAuthBusinessUnits._preparation(
      client: client,
      newId: newUuidV4,
    ).withUnit<void>(dbUuid, (execution) async {
      await fence.verifyExecutionDb(execution);
      await verifyCurrent();
    });
    requireReady(await client.status());
    await verifyCurrent();
    return _BoundWorkerUnits(
      M1fAuthBusinessUnits(client: client, newId: newUuidV4),
      fence,
      verifyCurrent,
    );
  } on ControlError catch (error) {
    throw AuthControlInstallationWait('native_${error.code}', error);
  } on MissingPluginException catch (error) {
    throw AuthControlInstallationWait('native_Unavailable', error);
  } on UnitCleanupPending catch (error) {
    throw AuthControlInstallationWait('native_cleanup_pending', error);
  }
}

/// The normal process-incarnation cut leaves a bound ledger Recovering even
/// when no previous reset or recovery plan is outstanding. This is R1 for
/// that same D. The broad bootstrap, first bind and recovery continuation
/// are deliberately outside this entry point.
Future<void> _verifyWorkerColdBinding(
  CampaignControlClient client,
  AuthCommitFence fence,
  ControlReply initial,
  Future<void> Function() verifyCurrent,
) async {
  final originalRoot = initial.data;
  final recovery = await client.transport.observeRecovery();
  if (recovery.state != ControlRecoveryState.idle ||
      recovery.phase != ControlRecoveryPhase.none ||
      recovery.origin != ControlRecoveryOrigin.none ||
      recovery.engineId != originalRoot['engineId']) {
    throw const AuthFenceWait('native_Recovering');
  }
  await verifyCurrent();
  final result = await AuthControlBootstrap(
    client: client,
    newId: newUuidV4,
    bootstrapDb: () async {
      final current = await fence.readDbUuid(fence.store.db);
      if (current != fence.dbUuid) throw const AuthFenceWait('db_unverified');
      return fence.dbUuid;
    },
    firstBind: _ExistingWorkerFirstBind(
      fence.dbUuid, originalRoot, verifyCurrent,
    ),
  ).run(endCapabilityOnFailure: true);
  if (result.status == ControlBootstrapStatus.unavailable) {
    throw AuthFenceWait(
      result.reason == 'cleanup_pending' ? 'native_cleanup_pending' : result.reason,
    );
  }
  // Another live root can win the original capability. The caller requires
  // a fresh Ready for this D, regardless of who completed that capability.
}

final class _ExistingWorkerFirstBind implements BootstrapFirstBind {
  const _ExistingWorkerFirstBind(this._database, this._root, this._verifyCurrent);
  final String _database;
  final Map<String, Object?> _root;
  final Future<void> Function() _verifyCurrent;

  @override
  Future<T> bind<T>({
    required String capability,
    required String dbUuid,
    required Future<Map<String, Object?>> Function() nativeStatus,
    required Future<T> Function() verify,
  }) async {
    await _verifyCurrent();
    final observed = await nativeStatus();
    if (dbUuid != _database ||
        observed['boundDbUuid'] != _database ||
        observed['code'] != 'Recovering' ||
        observed['resetState'] != 'Ready' ||
        observed['ledgerEpoch'] != _root['ledgerEpoch'] ||
        observed['processEpoch'] != _root['processEpoch'] ||
        observed['engineId'] != _root['engineId'] ||
        observed['rootId'] != _root['rootId']) {
      throw const AuthFenceWait('db_unverified');
    }
    return verify();
  }
}

final class _BoundWorkerUnits implements AuthBusinessUnitProvider {
  const _BoundWorkerUnits(this._native, this._fence, this._verifyCurrent);
  final M1fAuthBusinessUnits _native;
  final AuthCommitFence _fence;
  final Future<void> Function() _verifyCurrent;

  @override
  Future<T> withUnit<T>(
    String dbUuid,
    Future<T> Function(AuthExecutionContext) body,
  ) async {
    if (dbUuid != _fence.dbUuid) throw const AuthFenceWait('db_unverified');
    await _verifyCurrent();
    return _native.withUnit(dbUuid, (execution) async {
      await _fence.verifyExecutionDbOutsideTx(execution);
      await _verifyCurrent();
      return body(execution);
    });
  }
}

void registerM1fAuthProduct({
  required Future<CommunityStore?> Function() openStore,

  /// The creation-scope root the store from [openStore] uses (tests pass the explicit root they open the store
  /// with, like `CommunityStore.open(scopeRoot:)`; the product passes none = the platform no-backup root). The
  /// control-only source reads its program record there without opening the store (D221 §1.3).
  String? creationScopeRoot,
}) {
  AuthCommitFenceBindings.productBootstrap = () async {
    try {
      await OwnershipBroker.engine.retryPendingCleanups();
      if (OwnershipBroker.engine.bootstrapCleanupPending) {
        throw const AuthFenceWait('bootstrap_cleanup_pending');
      }
      await AuthControlSharing.requirePreparation(allowResetRetirement: true);
      CommunityStore? store;
      Future<CommunityStore> open() async => store ??=
          await openStore() ?? (throw const AuthFenceWait('store_unavailable'));
      final client = CampaignControlClient(
        AuthControlWiring.invoker ?? methodChannelInvoker(),
        newRequestId: newUuidV4,
      );
      // CREATION-SCOPE §5 (E5–E8): the legacy adoption inputs (OWNER's actual reader and recorder, this
      // process's F6 reading, the native intake observation) for the store [open] returns.
      Future<void> adoptionStep(
        Future<void> Function({
          required CommunityStore store,
          required FileCreationIdentityReader identity,
          required OwnerLegacyIntakeSource owner,
          required FileLegacyAdoptionRecorder recorder,
        })
        step,
      ) async {
        final store = await open();
        await step(
          store: store,
          identity: FileCreationIdentityReader(
            logicalStore: store.path,
            scopeRoot: store.creationScopeRoot,
          ),
          owner:
              ReconfirmationExecution.current?.ownerReader ??
              AuthControlWiring.legacyOwnerIntake ??
              const OwnerLegacyIntakeReader(),
          recorder: FileLegacyAdoptionRecorder(
            scopeRoot: store.creationScopeRoot,
          ),
        );
      }

      ControlReply status;
      try {
        status = await client.status();
      } on ControlError catch (error) {
        if (error.code != 'BootstrapRequired') rethrow;
        // BootstrapRequired is native's routing answer; the plan's origin decides who answers it (D221 §2.3).
        final observation = await client.transport.observeRecovery();
        switch (nativeOpeningForObservation(observation)) {
          case NativeControlRecoveryRequired(:final observation):
            // A damaged control-only family: the private source verifies the original records first. It never
            // opens CommunityStore (no migration/loader before verification, §1.3).
            await _recoverControlOnly(
              client,
              observation,
              open,
              creationScopeRoot,
            );
          case NativeAdoptionRequired():
            // Native holds a never-bound legacy family until its adoption is approved (E6/E8).
            await adoptionStep(
              ({
                required store,
                required identity,
                required owner,
                required recorder,
              }) => approveHeldLegacyStore(
                observation: observation,
                transport: client.transport,
                logicalStore: store.path,
                scopeRoot: store.creationScopeRoot,
                identity: identity,
                native: ObservedNativeLegacyIntake(client.transport),
                owner: owner,
                transfer: const MainProcessTransferEvidence(),
                recorder: recorder,
                newId: newUuidV4,
              ),
            );
          case NativeLedgerOpened():
            throw const ControlV2ProtocolError(
              'bootstrap_required_without_plan',
            );
        }
        status = await client.status();
      }
      final opened = status.data;
      final old = opened['boundDbUuid'] as String?;
      if (old == null || status.code == 'Recovering') {
        final result = await AuthControlBootstrap(
          client: client,
          newId: newUuidV4,
          // D253: the first bind reads the creation record of the store this bootstrap opened (already open by
          // the time the bind runs), under the creation root that store was opened with.
          firstBind: _OpenedStoreFirstBind(open),
          bootstrapDb: () async {
            if (old == null) {
              // A never-bound ledger over a pre-4.9 store with no creation record: adopt it first, so the D read
              // here is the adoption's D and the first bind activates its record (E5–E7).
              await adoptionStep(
                ({
                  required store,
                  required identity,
                  required owner,
                  required recorder,
                }) => adoptUnrecordedStore(
                  nativeStatus: opened,
                  logicalStore: store.path,
                  identity: identity,
                  native: ObservedNativeLegacyIntake(client.transport),
                  owner: owner,
                  transfer: const MainProcessTransferEvidence(),
                  recorder: recorder,
                ),
              );
              return AuthControlWiring.ensureDbIncarnation(await open());
            }
            final local = await AuthControlWiring.readDbIncarnation(
              await open(),
            );
            if (local != old) throw const AuthFenceWait('db_unverified');
            return local!;
          },
        ).run(endCapabilityOnFailure: true);
        if (result.reason != 'BootstrapReady' &&
            result.reason != 'bootstrap_ready_observed') {
          throw AuthFenceWait('bootstrap_${result.reason}');
        }
        status = await client.status();
      }
      final bound = status.data['boundDbUuid'] as String?;
      if (old != null && old != bound) {
        throw const AuthFenceWait('db_unverified');
      }
      if (bound == null) throw const AuthFenceWait('db_unverified');
      final preparation = M1fAuthBusinessUnits._preparation(
        client: client,
        newId: newUuidV4,
      );
      final business = M1fAuthBusinessUnits(client: client, newId: newUuidV4);
      await preparation.withUnit<void>(bound, (execution) async {
        try {
          await AuthCommitFence(
            store: await open(),
            dbUuid: bound,
          ).verifyExecutionDb(execution);
        } on AuthDbObservedMismatch catch (error) {
          throw AuthControlInstallationWait('db_unverified', error);
        }
      });
      return AuthProductResources(
        store: store!,
        dbUuid: bound,
        protection: M1fAuthProtection(client: client),
        businessUnits: business,
        preparationUnits: preparation,
      );
    } on UnitCleanupPending catch (error) {
      Object primary = error;
      while (primary is UnitCleanupPending) {
        primary = primary.primaryCause ?? primary.cause;
      }
      throw AuthControlInstallationWait(
        primary is AuthFenceWait ? primary.code : 'native_cleanup_pending',
        error,
      );
    } on ControlError catch (error) {
      throw AuthControlInstallationWait('native_${error.code}', error);
    } on CreationActivationRefused catch (error) {
      // A legacy adoption refusal keeps its typed reason (diagnostics allowlist), like the first-bind refusals.
      throw AuthControlInstallationWait(error.reason, error);
    } on MissingPluginException catch (error) {
      throw AuthControlInstallationWait('native_Unavailable', error);
    }
  };
}

/// CREATION-SCOPE §4 first bind for the product gateway: [ActivationFirstBind] with OWNER's file port and reader
/// for the community store that `bootstrapDb` opened (same path, same creation root).
final class _OpenedStoreFirstBind implements BootstrapFirstBind {
  const _OpenedStoreFirstBind(this._store);
  final Future<CommunityStore> Function() _store;

  @override
  Future<T> bind<T>({
    required String capability,
    required String dbUuid,
    required Future<Map<String, Object?>> Function() nativeStatus,
    required Future<T> Function() verify,
  }) async {
    final store = await _store();
    final status = await nativeStatus();
    Future<T> bindOriginal(Future<T> Function() checkedVerify) =>
        ActivationFirstBind(
          owner: FileCreationActivationPort(scopeRoot: store.creationScopeRoot),
          identity: FileCreationIdentityReader(
            logicalStore: store.path,
            scopeRoot: store.creationScopeRoot,
          ),
        ).bind<T>(
          capability: capability,
          dbUuid: dbUuid,
          nativeStatus: () async => status,
          verify: checkedVerify,
        );
    if (status['boundDbUuid'] != null) return bindOriginal(verify);
    final original = await creationRecordRead(
      store.path,
      scopeRoot: store.creationScopeRoot,
    );
    final raw = original is CreationRecordPresent
        ? original.record['intakeEvidence']
        : null;
    final fields = raw is String ? jsonDecode(raw) : null;
    if (fields is! Map || fields['format'] != d370AliasIntakeFormat) {
      return bindOriginal(verify);
    }
    final alias = decodeD370OwnerEnvelope(fields);
    final input =
        await (ReconfirmationExecution.current?.ownerReader ??
                AuthControlWiring.legacyOwnerIntake ??
                const OwnerLegacyIntakeReader())
            .read(store.path);
    final evidence = input.ownerEvidence;
    if (evidence == null ||
        input.sameAndroidOwner != true ||
        evidence.digest != (alias['owner'] as Map)['digest'] ||
        input.incarnation != dbUuid ||
        alias['dbUuid'] != dbUuid) {
      throw const CreationActivationRefused('creation_binding_mismatch');
    }
    return evidence.protect(() async {
      Future<void> recheck() async {
        await evidence.verify();
        final f6 = await const MainProcessTransferEvidence().read(store.path);
        if (f6.judgment != LegacyTransferJudgment.notTransferred ||
            f6.quarantine is QuarantineInProgress) {
          throw const CreationActivationRefused('creation_binding_mismatch');
        }
      }

      await recheck();
      return bindOriginal(() async {
        await recheck();
        return verify();
      });
    });
  }
}
