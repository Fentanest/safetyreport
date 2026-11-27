import '../../services/sync_operation_admission.dart' show SyncSqlParticipation;
import 'package:sqflite/sqflite.dart';
import '../auth/auth_commit_fence.dart' show ExternalAuthSession;
import '../community_store.dart';
import '../sharing/sharing_status.dart';
import 'persistence.dart';
import 'product_authority.dart';

/// Sharing-service adapter only. CONTROL owns the original operation evidence,
/// auth ticket/context, live admission, transaction and busy-unwind contract.
class NormalV3Writer {
  NormalV3Writer._(this._authority);
  final NormalProductAuthority _authority;

  static Future<T> run<T>({
    required CommunityStore store,
    required SharingStatusService sharing,
    required String owner,
    required Future<ExternalAuthSession?> Function() readSession,
    required Future<T> Function(NormalV3Writer) body,
    SyncSqlParticipation? participation,
  }) => NormalProductAuthority.run(
    participation: participation,
    store: store,
    owner: owner,
    readSession: readSession,
    isSharingActive: sharing.isSharingActiveForUpload,
    body: (authority) => body(NormalV3Writer._(authority)),
  );

  Future<T> atomic<T>(Future<T> Function(Transaction) action) =>
      _authority.atomic(action);
  Future<T> verifyRead<T>(Future<T> Function(Transaction) read) =>
      _authority.verifyRead(read);
  Future<bool> currentInRead(DatabaseExecutor executor) =>
      _authority.currentInRead(executor);
  Future<bool> currentInTx(DatabaseExecutor executor) =>
      _authority.currentInTx(executor);
  SqlV3State state(String scope) => _authority.state(scope);
  SqlV3State stateIn(Transaction tx, String scope) =>
      _authority.stateIn(tx, scope);
}
