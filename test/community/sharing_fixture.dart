import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';

/// Dependency fake for tests whose subject is a different gate/controller.
/// Real selection/fresh-server behavior is tested with SharingStatusService.
class AllowedSharing extends SharingStatusService {
  AllowedSharing({this.allowed = true});
  bool allowed;
  @override
  Future<SharingStatus> check() async => SharingStatus(
    mayQueryServer: allowed,
    server: allowed
        ? SharingServerDecision.allowed
        : SharingServerDecision.denied,
  );
  @override
  Future<bool> isSharingActive() async => allowed;
  @override
  Future<bool> mayQueryServer() async => allowed;
}

Future<void> seedBoundWriterAuthority(
  CommunityStore store, {
  String owner = 'fixture-owner',
  String login = 'fixture-login',
}) async {
  final database = (await store.meta('db_incarnation'))!;
  await store.db.execute(AuthCommitFence.schema);
  await store.db.insert('auth_authority', {
    'id': 1,
    'format_version': 1,
    'db_incarnation': database,
    'auth_generation': 1,
    'phase': 'stable',
    'owner_id': owner,
    'login_instance': login,
  });
}
