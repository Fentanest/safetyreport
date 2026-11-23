import 'auth_commit_fence.dart';

/// FLOW binds its one assembled SharingStatusService. No default service,
/// cached allowed flag or separate selection source is constructed here.
class AuthControlSharing {
  static Object? _service;
  static Future<bool> Function()? _mayQuery;
  static Future<bool> Function()? _active;

  static void unbind() {
    _service = null;
    _mayQuery = null;
    _active = null;
  }

  static void bind({
    required Object service,
    required Future<bool> Function() mayQueryServer,
    required Future<bool> Function() isSharingActive,
  }) {
    _service = service;
    _mayQuery = mayQueryServer;
    _active = isSharingActive;
  }

  static Future<bool> mayPrepare() => _allowed(_mayQuery);
  static Future<bool> mayRunBusiness() => _allowed(_active);
  static Future<void> requirePreparation() async {
    if (!await mayPrepare()) throw const AuthFenceWait('sharing_not_allowed');
  }

  static Future<void> requireBusiness() async {
    if (!await mayRunBusiness()) {
      throw const AuthFenceWait('sharing_not_allowed');
    }
  }

  static Future<bool> _allowed(Future<bool> Function()? check) async {
    final service = _service;
    if (service == null || check == null) {
      throw const AuthFenceWait('sharing_status_unavailable');
    }
    final allowed = await check();
    if (!identical(_service, service)) {
      throw const AuthFenceWait('sharing_scope_changed');
    }
    return allowed;
  }
}
