import 'package:sqflite/sqflite.dart' show Transaction;
import '../../services/sync_operation_admission.dart';
import '../community_store.dart';
import 'auth_commit_fence.dart' show AuthExecutionContext, AuthFenceWait;

/// Local durable job control, never a data-upload permit. Collector checkpoints
/// join only their original live SQL owner; independent job control takes one
/// short personal admission and releases it before collection or HTTP starts.
final class SharingJobWrites {
  SharingJobWrites(this.store);
  final CommunityStore store;

  Future<T> collector<T>(Future<T> Function(Transaction) action) =>
      _write(action, collectorOnly: true);

  Future<T> job<T>(Future<T> Function(Transaction) action) =>
      _write(action, collectorOnly: false);

  Future<T> _write<T>(
    Future<T> Function(Transaction) action, {
    required bool collectorOnly,
  }) async {
    Future<T> joined() async {
      final cap = SyncOperationAdmission.issueSqlParticipation();
      if (cap == null) {
        throw const AuthFenceWait('sharing_job_admission_unavailable');
      }
      return cap.runSql(
        () => store.transaction((tx) async {
          await cap.requireInTx(tx);
          final value = await action(tx);
          await cap.requireInTx(tx);
          return value;
        }),
      );
    }

    if (SyncOperationAdmission.ownsCurrentSync) return joined();
    if (collectorOnly) {
      throw const AuthFenceWait('sharing_collector_not_current');
    }
    if (AuthExecutionContext.current != null) {
      throw const AuthFenceWait('sharing_job_lock_order');
    }
    final result = await SyncOperationAdmission.runPersonal<_JobResult<T>?>(
      () async => _JobResult(await joined()),
      null,
      openStore: () async => store,
    );
    if (result == null) throw const AuthFenceWait('sharing_job_admission_busy');
    return result.value;
  }
}

final class _JobResult<T> {
  const _JobResult(this.value);
  final T value;
}
