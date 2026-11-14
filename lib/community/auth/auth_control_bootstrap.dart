// Common auth bootstrap only: no product slice, planner, campaign or challenge.
import '../community_store.dart';
import '../diagnostics/runtime_diagnostics.dart';
import '../campaign/control/control_channel.dart';
import '../campaign/control/ownership.dart';

enum ControlBootstrapStatus { ran, waiting, unavailable }

class ControlBootstrapResult {
  ControlBootstrapResult(this.status, this.reason, this.trace);
  final ControlBootstrapStatus status;
  final String reason;
  final List<String> trace;
  WorkerCompletionProof? completion;
}

class AuthControlBootstrap {
  AuthControlBootstrap({
    required this.client,
    required this.bootstrapDb,
    required this.newId,
    OwnershipBroker? broker,
  }) : broker = broker ?? client.broker;
  final CampaignControlClient client;
  final Future<String> Function()? bootstrapDb;
  final String Function() newId;
  final OwnershipBroker broker;
  Future<ControlBootstrapResult> run({
    WorkerSession? session,

    /// Foreground auth install: when OUR bootstrap I/O has finished without a verified DB, tell native to
    /// release our capability (bootstrapActualEnd) so a same-process retry is not stuck on Busy. The Worker
    /// path leaves this false: its bootstrap channel reports the actual end itself.
    bool endCapabilityOnFailure = false,
  }) async {
    final open = bootstrapDb;
    if (open == null) {
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.bootstrap,
        RuntimeDiagStage.result,
        code: 'bootstrap_unavailable',
      );
      return ControlBootstrapResult(
        ControlBootstrapStatus.waiting,
        'bootstrap_unavailable',
        [],
      );
    }
    RuntimeDiagnostics.emit(RuntimeDiagEvent.bootstrap, RuntimeDiagStage.start);
    final trace = <String>[];
    final bootstrapOp = broker.beginBootstrapScope();
    if (bootstrapOp == null) {
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.bootstrap,
        RuntimeDiagStage.result,
        code: 'bootstrap_observed',
      );
      return ControlBootstrapResult(
        ControlBootstrapStatus.waiting,
        'bootstrap_observed',
        trace,
      );
    }
    final beginRequest = broker.prepareBootstrapRequest(bootstrapOp, newId());
    ControlBootstrapResult done(ControlBootstrapStatus st, String reason) {
      broker.endBootstrapScope(bootstrapOp);
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.bootstrap,
        RuntimeDiagStage.result,
        code: reason,
      );
      final r = ControlBootstrapResult(st, reason, trace);
      if (session != null) r.completion = broker.completionProof(session);
      return r;
    }

    // Foreground end obligation (Astra 41e3c317): fixed on the bootstrap record when native Granted, kept
    // until native CONFIRMS that capability is gone. OwnedIoRunning -> WorkQuiescent -> EndInFlight ->
    // ClosedOwned, or CleanupPending (the scope stays registered: no new bootstrap I/O, no admission).
    BootstrapEnd? ownedEnd;
    Future<bool> sendOwnedEnd(BootstrapEnd end) async {
      try {
        final r = await client.bootstrapActualEnd(
          capability: end.capability,
          requestId: end.requestId,
          ledgerEpoch: end.ledgerEpoch,
          processEpoch: end.processEpoch,
        );
        // Only the method's own confirmation counts; ProtocolUnknown / wrong shape is NOT an end.
        return r.code == 'Ended';
      } on ControlError catch (e) {
        if (e.code != 'Stale') return false;
        // Native identity moved on: the old process (and with it the capability) is gone — but only a VALID
        // status proves that. A null / malformed / ProtocolUnknown status stays Pending; only a Ready/Recovering
        // status carrying well-formed epoch identifiers is compared with the ORIGINAL identity (never rewritten).
        try {
          final st = await client.status();
          final uuid = RegExp(
            r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
          );
          final process = st.data['processEpoch'],
              ledger = st.data['ledgerEpoch'];
          if ((st.code != 'Ready' && st.code != 'Recovering') ||
              process is! String ||
              ledger is! String ||
              !uuid.hasMatch(process) ||
              !uuid.hasMatch(ledger)) {
            return false;
          }
          return process != end.processEpoch || ledger != end.ledgerEpoch;
        } catch (_) {
          return false;
        }
      } catch (_) {
        return false;
      }
    }

    // Only after our own bootstrap Future has settled (never while it can still touch the DB). True when no
    // obligation remains (nothing owned, or native confirmed the end); false leaves CleanupPending.
    Future<bool> releaseOwnedCapability() async {
      final end = ownedEnd;
      if (!endCapabilityOnFailure || end == null) return true;
      ownedEnd = null;
      broker.registerBootstrapEnd(bootstrapOp, end, () => sendOwnedEnd(end));
      for (var i = 0; i < 3; i++) {
        if (await broker.runBootstrapCleanup(bootstrapOp)) return true;
      }
      return false;
    }

    ControlBootstrapResult pendingDone() {
      // The scope is NOT ended: the owner keeps the original end request until native confirms it.
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.bootstrap,
        RuntimeDiagStage.result,
        code: 'bootstrap_cleanup_pending',
      );
      return ControlBootstrapResult(
        ControlBootstrapStatus.unavailable,
        'cleanup_pending',
        trace,
      );
    }

    Future<ControlBootstrapResult> failDone(
      ControlBootstrapStatus st,
      String reason,
    ) async =>
        await releaseOwnedCapability() ? done(st, reason) : pendingDone();

    try {
      final status = await client.status(); // native-only; no business I/O.
      if (status.code == 'Ready' && status.data['boundDbUuid'] != null) {
        broker.confirmRequest(
          beginRequest,
        ); // unsent request; no native allocation
        session?.bootstrapEmptyScope = true;
        return done(ControlBootstrapStatus.waiting, 'bootstrap_no_grant');
      }
      final b = await client.beginBootstrap(requestId: beginRequest);
      final cap = b.data['capability'] as String?;
      final hasCap = cap != null && cap.isNotEmpty;
      if (!b.grant && hasCap) {
        // capability는 있는데 최초 grant가 아니다: 같은 engine의 다른 bootstrap 실행을 관찰했다.
        // 우리 I/O가 아니므로 완료 proof 없음(Observed).
        RuntimeDiagnostics.emit(
          RuntimeDiagEvent.bootstrap,
          RuntimeDiagStage.observed,
          code: 'bootstrap_observed',
        );
        trace.add('bootstrap:observed');
        broker.endBootstrapScope(bootstrapOp);
        return ControlBootstrapResult(
          ControlBootstrapStatus.waiting,
          'bootstrap_observed',
          trace,
        );
      }
      if (!b.grant || !hasCap) {
        // 이미 Ready·다른 engine이 bootstrap 중(Busy): 이 dispatcher의 bootstrap scope는 비어 있다.
        trace.add('bootstrap:no_grant');
        session?.bootstrapEmptyScope = true;
        return done(ControlBootstrapStatus.waiting, 'bootstrap_no_grant');
      }
      // 최초 capability: 자기 I/O를 시작한다. 이 Future가 실제로 끝날 때까지 완료 증거는 없다.
      session?.bootstrapIoStarted = true;
      if (endCapabilityOnFailure) {
        ownedEnd = BootstrapEnd(
          capability: cap,
          requestId: newId(),
          ledgerEpoch: client.ledgerEpoch ?? '',
          processEpoch: client.processEpoch ?? '',
        );
      }
      String uuid;
      try {
        uuid = await broker.runWork(bootstrapOp, open);
        RuntimeDiagnostics.emit(
          RuntimeDiagEvent.bootstrap,
          RuntimeDiagStage.observed,
          code: 'db_local_verified',
          db: uuid,
        );
      } catch (e) {
        RuntimeDiagnostics.emit(
          RuntimeDiagEvent.bootstrap,
          RuntimeDiagStage.error,
          code: 'bootstrap_failed',
          error: e,
        );
        session?.bootstrapIoEnded = true; // 예외로 끝났다 = I/O가 끝났다
        return await failDone(
          ControlBootstrapStatus.unavailable,
          'bootstrap_failed',
        );
      }
      session?.bootstrapIoEnded = true;
      final v = await client.bootstrapDbVerified(capability: cap, dbUuid: uuid);
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.bootstrap,
        RuntimeDiagStage.observed,
        code: v.code,
        db: uuid,
      );
      trace.add('bootstrap:${v.code == 'Ready' ? 'ready' : 'not_ready'}');
      if (v.code != 'Ready') {
        return await failDone(ControlBootstrapStatus.waiting, 'Recovering');
      }
      return done(
        v.code == 'Ready'
            ? ControlBootstrapStatus.ran
            : ControlBootstrapStatus.waiting,
        v.code == 'Ready' ? 'BootstrapReady' : 'Recovering',
      );
    } on ControlError catch (e) {
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.bootstrap,
        RuntimeDiagStage.error,
        code: e.code,
        error: e,
      );
      // 자기 I/O가 시작됐고 아직 끝나지 않았을 수는 없다(await 완료 후에만 여기 온다).
      return await failDone(ControlBootstrapStatus.unavailable, e.code);
    } catch (e) {
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.bootstrap,
        RuntimeDiagStage.error,
        code: 'bootstrap_failed',
        error: e,
      );
      return failDone(ControlBootstrapStatus.unavailable, 'bootstrap_failed');
    }
  }
}

/// Canonical DB identity and transport injection shared by auth entry points.
class AuthControlWiring {
  static ControlInvoker? invoker;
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
