import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart' show SystemNavigator;

import 'local_db_service.dart';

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
  static bool Function() backgroundWork = () => LocalDbService.hasBackgroundWork;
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

  static Future<void> closeThenPop() async {
    await closeDatabaseBeforeExit();
    await pop();
  }
}
