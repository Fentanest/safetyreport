import '../../services/community_auth_service.dart';
import '../campaign/control/ownership.dart';
import '../community_store.dart';
import '../sharing/sharing_assembly.dart';
import 'auth_commit_fence.dart' show AuthFenceWait;
import 'shared_scope_assessment.dart';

/// D213: the one FLOW service supplies selection/history only. The strict auth
/// service and original local broker supply shared obligations; OWNER supplies
/// its strict personal owner/file/config/phase snapshot. No 206/native call and
/// no inferred local-only route is made by this assembly.
SharedScopeReader assembleSharedScopeReader({
  required CommunityStore store,
  required Future<SharedLocalEvidence> Function() readLocal,
  CommunityAuthService? auth,
  OwnershipBroker? broker,
}) {
  final sharing = SharingScope.service;
  if (sharing == null) throw const AuthFenceWait('sharing_status_unavailable');
  return SharedScopeReader(
    store: store,
    sessions: auth ?? CommunityAuthService.instance,
    readLocal: readLocal,
    readSelection: () async {
      if (!identical(SharingScope.service, sharing)) {
        throw const AuthFenceWait('sharing_scope_changed');
      }
      final mayQuery = await sharing.mayQueryServer();
      final history = await sharing.hadValidConsent();
      if (!identical(SharingScope.service, sharing)) {
        throw const AuthFenceWait('sharing_scope_changed');
      }
      return SharedSelectionEvidence(
        mayQueryServer: mayQuery,
        hadValidConsent: history,
      );
    },
    readOwnedActivity: () async =>
        (broker ?? OwnershipBroker.engine).inspectSharedActivity(),
  );
}
