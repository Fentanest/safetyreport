import 'package:flutter/foundation.dart'
    show
        TargetPlatform,
        ValueListenable,
        ValueNotifier,
        defaultTargetPlatform,
        kIsWeb,
        visibleForTesting;
import 'package:flutter/services.dart' show MethodChannel, SystemNavigator;

import 'local_db_service.dart';
import 'owned_control_disposal.dart';

/// What the app shows while it closes itself (ENGINE-ORPHAN 6). null = nothing to show.
enum AppExitCleanup { cleaning, blocked }

/// The app closing itself (first-screen back/X, update-required back, storage-recovery exit, main exit).
/// Close the personal DB first and wait for the real close ACK, so the engine is not destroyed while its
/// SQLite helper still holds the handle (an orphan that blocks file replacement until reclaimed;
/// file-storage-c2.md "engine 종료와 lease"). Bounded: after [limit] the app closes as before. While
/// background work (sync, map conversion) holds the DB no quick ACK is possible, so it is not attempted.
class AppExit {
  AppExit._();

  static const limit = Duration(seconds: 3);
  static const _exitChannel = MethodChannel(
    'com.fentanest.mysafetyreport/app_exit',
  );

  @visibleForTesting
  static Future<void> Function() closeDatabase = LocalDbService.closeDb;
  @visibleForTesting
  static bool Function() backgroundWork = () =>
      LocalDbService.hasBackgroundWork;
  @visibleForTesting
  static Future<void> Function() pop = _finishApp;

  static Future<void> _finishApp() {
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      return _exitChannel.invokeMethod<void>('finish');
    }
    return SystemNavigator.pop();
  }

  static Future<void> closeDatabaseBeforeExit() async {
    if (backgroundWork()) return;
    try {
      await closeDatabase().timeout(limit);
    } catch (_) {
      // Close continues on its own; leaving is not blocked further.
    }
  }

  /// Plain on-screen text for [cleanup] (user-facing; no internal terms).
  static const cleaningText = '정리하는 중이에요. 잠시만 기다려 주세요.';
  static const blockedText = '정리를 마치지 못해 아직 앱을 닫지 않았어요. 잠시 뒤 다시 닫아 주세요.';
  static const retryLabel = '다시 닫기';
  static const continueLabel = '계속 쓰기';

  /// The ONE live exit flow (review round-2 P1). A blocked cleanup does not end the wait — the operation keeps
  /// retrying on progress and `done` completes only on actual completion — so "blocked" is a stage event shown
  /// by the notice, and the user's choices act on this flow, never on a return value.
  static _ExitFlow? _flow;

  /// "계속 쓰기" (any stage, P3-D): cancel the waiting exit flow and return to the app. The cleanup operation itself stays
  /// (it is shared and keeps retrying); when it completes later this cancelled flow closes nothing.
  static void dismissBlocked() {
    final flow = _flow;
    _flow = null;
    _closing =
        null; // the cancelled closing never closes; a later close starts a new one
    flow?.cancelled = true;
    _cleanup.value = null;
  }

  /// "다시 닫기": keep closing. If an exit flow is still waiting it is kept (one flow, never one per tap) and the
  /// notice returns to "정리하는 중" until the next stage; a cancelled exit is not revived here.
  static void retryBlockedExit() {
    final flow = _flow;
    if (flow == null || flow.cancelled) {
      _cleanup.value = null;
      return;
    }
    _cleanup.value = AppExitCleanup.cleaning;
  }

  static final ValueNotifier<AppExitCleanup?> _cleanup = ValueNotifier(null);

  /// Drives the "정리 중" display while the app closes itself.
  static ValueListenable<AppExitCleanup?> get cleanup => _cleanup;

  @visibleForTesting
  static void debugResetCleanup() {
    _cleanup.value = null;
    _flow = null;
    _closing = null;
  }

  /// Waits for the original owned control cleanup of this engine and reports whether it ACTUALLY completed;
  /// [onStage] receives each progress stage. Test seam; production uses the CONTROL operation (same broker →
  /// same operation, `done` succeeds only on actual completion, blocked keeps it pending).
  @visibleForTesting
  static Future<bool> Function(void Function(OwnedControlDisposalStage) onStage)
  ownedControlDisposal = _ownedControlDisposal;

  static Future<bool> _ownedControlDisposal(
    void Function(OwnedControlDisposalStage) onStage,
  ) async {
    final operation = beginOwnedControlDisposal();
    void report() => onStage(operation.status.value.stage);
    operation.status.addListener(report);
    report();
    try {
      return (await operation.done).complete;
    } finally {
      operation.status.removeListener(report);
    }
  }

  /// The engine is disposed only after the original owned control cleanup actually completed. While it
  /// runs, [cleanup] says so; if it cannot finish, the app stays open (no time limit turns it into done).
  /// The 3-second personal DB close below is NOT control completion.
  static Future<void> closeThenPop() {
    final live = _closing;
    if (live != null) return live; // one closing (close→pop) per live exit flow
    late final Future<void> mine;
    mine = () async {
      try {
        if (!await waitOwnedControlBeforeExit()) return;
        await closeDatabaseBeforeExit();
        await pop();
      } finally {
        if (identical(_closing, mine)) _closing = null;
      }
    }();
    _closing = mine;
    return mine;
  }

  static Future<void>? _closing;

  /// Every self-exit path (also main's startup failure exit) awaits this before ending the engine. Returns true
  /// only after the owned control cleanup ACTUALLY completed and this exit was not cancelled by "계속 쓰기";
  /// meanwhile [cleanup] drives "정리 중" / the blocked notice from the operation's stage events. Concurrent
  /// callers join the one live flow.
  static Future<bool> waitOwnedControlBeforeExit() {
    final live = _flow;
    if (live != null && !live.cancelled) return live.result;
    final flow = _ExitFlow();
    _flow = flow;
    flow.result = () async {
      final complete = await ownedControlDisposal((stage) {
        if (flow.cancelled) return;
        _cleanup.value = switch (stage) {
          OwnedControlDisposalStage.complete => null,
          OwnedControlDisposalStage.blocked => AppExitCleanup.blocked,
          _ => AppExitCleanup.cleaning,
        };
      });
      if (identical(_flow, flow)) _flow = null;
      if (flow.cancelled) return false;
      if (!complete) {
        // Not reachable with the production operation (`done` waits for completion); kept closed: never leave.
        _cleanup.value = AppExitCleanup.blocked;
        return false;
      }
      _cleanup.value = null;
      return true;
    }();
    return flow.result;
  }
}

class _ExitFlow {
  bool cancelled = false;
  late final Future<bool> result;
}
