import 'package:flutter/foundation.dart';
import 'local_db_service.dart';

/// Finish the owned worker even when its database close fails. Storage keeps
/// an unacknowledged native lease fail-closed; this never fabricates an ACK.
Future<void> finishWorkerAfterDbClose(
  Future<void> Function() finish, {
  Future<void> Function()? closeDatabase,
}) async {
  try {
    await (closeDatabase ?? LocalDbService.closeDb)();
  } catch (_) {
    debugPrint('FILE_STORAGE worker_close_failed');
  }
  await finish();
}
