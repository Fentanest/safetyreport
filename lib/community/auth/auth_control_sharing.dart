import 'dart:async';

import 'auth_commit_fence.dart';

typedef _SharingBinding = ({
  Object service,
  Future<bool> Function() mayQuery,
  Future<bool> Function() active,
});

/// FLOW binds its one assembled SharingStatusService. No default service,
/// cached allowed flag or separate selection source is constructed here.
class AuthControlSharing {
  static _SharingBinding? _foreground;
  static final _workerKey = Object();
  static _SharingBinding? get _current =>
      Zone.current[_workerKey] as _SharingBinding? ?? _foreground;

  static void unbind() {
    _foreground = null;
  }

  static void bind({
    required Object service,
    required Future<bool> Function() mayQueryServer,
    required Future<bool> Function() isSharingActive,
  }) {
    _foreground = (
      service: service,
      mayQuery: mayQueryServer,
      active: isSharingActive,
    );
  }

  static Future<T> withWorkerSharing<T>({
    required Object service,
    required Future<bool> Function() mayQueryServer,
    required Future<bool> Function() isSharingActive,
    required Future<T> Function() body,
  }) => runZoned(
    body,
    zoneValues: {
      _workerKey: (
        service: service,
        mayQuery: mayQueryServer,
        active: isSharingActive,
      ),
    },
  );

  static Future<bool> mayPrepare() => _allowed(preparation: true);
  static Future<bool> mayRunBusiness() => _allowed(preparation: false);
  static Future<void> requirePreparation() async {
    if (!await mayPrepare()) throw const AuthFenceWait('sharing_not_allowed');
  }

  static Future<void> requireBusiness() async {
    if (!await mayRunBusiness()) {
      throw const AuthFenceWait('sharing_not_allowed');
    }
  }

  static Future<bool> _allowed({required bool preparation}) async {
    final binding = _current;
    if (binding == null) {
      throw const AuthFenceWait('sharing_status_unavailable');
    }
    final allowed = await (preparation ? binding.mayQuery() : binding.active());
    if (!identical(_current?.service, binding.service)) {
      throw const AuthFenceWait('sharing_scope_changed');
    }
    return allowed;
  }
}
