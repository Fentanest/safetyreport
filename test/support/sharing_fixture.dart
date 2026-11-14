import 'package:safetyreport/community/auth/auth_control_sharing.dart';

/// Explicit selected/active fixture for existing shared-auth tests. Production
/// defaults remain unbound; selection denial is tested with the same binding.
void bindSelectedSharingFixture() {
  final service = Object();
  AuthControlSharing.bind(
    service: service,
    mayQueryServer: () async => true,
    isSharingActive: () async => true,
  );
}
