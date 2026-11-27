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
