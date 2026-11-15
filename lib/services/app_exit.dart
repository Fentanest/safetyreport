import 'package:flutter/foundation.dart'
    show ValueListenable, ValueNotifier, visibleForTesting;
import 'package:flutter/services.dart' show SystemNavigator;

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

  @visibleForTesting
  static Future<void> Function() closeDatabase = LocalDbService.closeDb;
  @visibleForTesting
  static bool Function() backgroundWork = () =>
      LocalDbService.hasBackgroundWork;
  @visibleForTesting
  static Future<void> Function() pop = SystemNavigator.pop;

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

  /// The exit that was blocked, re-run as a whole by [retryBlockedExit] (review P3-2: the notice never traps).
  static Future<void> Function()? _retryExit;

  /// "계속 쓰기": close the blocked notice and return to the app (the cleanup itself stays pending, untouched).
  static void dismissBlocked() {
    if (_cleanup.value != AppExitCleanup.blocked) return;
    _retryExit = null;
    _cleanup.value = null;
  }

  /// "다시 닫기": run the same blocked exit again (it waits on the same owned cleanup operation).
  static Future<void> retryBlockedExit() async {
    if (_cleanup.value != AppExitCleanup.blocked) return;
    final retry = _retryExit;
    _retryExit = null;
    if (retry == null) {
      _cleanup.value = null;
      return;
    }
    _cleanup.value = AppExitCleanup.cleaning;
    await retry();
  }

  static final ValueNotifier<AppExitCleanup?> _cleanup = ValueNotifier(null);

  /// Drives the "정리 중" display while the app closes itself.
  static ValueListenable<AppExitCleanup?> get cleanup => _cleanup;

  @visibleForTesting
  static void debugResetCleanup() {
    _cleanup.value = null;
    _retryExit = null;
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
  static Future<void> closeThenPop() async {
    if (!await waitOwnedControlBeforeExit(retry: closeThenPop)) return;
    await closeDatabaseBeforeExit();
    await pop();
  }

  /// Every self-exit path (also main's startup failure exit) awaits this before ending the engine. Returns
  /// true only after the owned control cleanup ACTUALLY completed; meanwhile [cleanup] drives "정리 중".
  static Future<bool> waitOwnedControlBeforeExit({
    Future<void> Function()? retry,
  }) async {
    final complete = await ownedControlDisposal((stage) {
      _cleanup.value = switch (stage) {
        OwnedControlDisposalStage.complete => null,
        OwnedControlDisposalStage.blocked => AppExitCleanup.blocked,
        _ => AppExitCleanup.cleaning,
      };
    });
    if (!complete) {
      _retryExit = retry;
      _cleanup.value = AppExitCleanup.blocked;
      return false;
    }
    _retryExit = null;
    _cleanup.value = null;
    return true;
  }
}
