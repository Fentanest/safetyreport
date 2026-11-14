// rethrowSqlAuthorityFailure: 권한·수명 실패는 그대로 다시 던지고 나머지는 통과시킨다.
// lib/community/v3/app_runtime.dart:305가 지금도 쓰는 유지 함수다.
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart' as core;
import 'package:safetyreport/community/auth/authorized_sql.dart' as auth;
import 'package:safetyreport/community/auth/sql_authority_errors.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_executor.dart';
import 'package:safetyreport/community/v3/client.dart';

void main() {
  Object captureThrow(void Function() f) {
    try {
      f();
    } catch (e) {
      return e;
    }
    return const _Passed();
  }

  test('authority failures are rethrown identical, others pass through', () {
    final stale = auth.AuthStale('x');
    expect(
      captureThrow(() => rethrowSqlAuthorityFailure(stale, StackTrace.empty)),
      same(stale),
    );
    final unavailable = auth.AuthUnavailable('x');
    expect(
      captureThrow(
        () => rethrowSqlAuthorityFailure(unavailable, StackTrace.empty),
      ),
      same(unavailable),
    );
    const declined = auth.AuthBusinessWriteDeclined();
    expect(
      captureThrow(() => rethrowSqlAuthorityFailure(declined, StackTrace.empty)),
      same(declined),
    );
    final control = ControlError('Invalid');
    expect(
      captureThrow(() => rethrowSqlAuthorityFailure(control, StackTrace.empty)),
      same(control),
    );
    const pending = UnitCleanupPending('h', 'c');
    expect(
      captureThrow(() => rethrowSqlAuthorityFailure(pending, StackTrace.empty)),
      same(pending),
    );
    const fenceWait = core.AuthFenceWait('write_not_granted');
    expect(
      captureThrow(
        () => rethrowSqlAuthorityFailure(fenceWait, StackTrace.empty),
      ),
      same(fenceWait),
    );
    const mismatch = V3Failure('context_mismatch', retryable: false);
    expect(
      captureThrow(
        () => rethrowSqlAuthorityFailure(mismatch, StackTrace.empty),
      ),
      same(mismatch),
    );
    // 통과해야 하는 것들 (삼키지도 않고 바꾸지도 않는다).
    expect(
      captureThrow(
        () => rethrowSqlAuthorityFailure(
          const core.AuthStorageWait(),
          StackTrace.empty,
        ),
      ),
      isA<_Passed>(),
    );
    expect(
      captureThrow(
        () => rethrowSqlAuthorityFailure(
          const V3Failure('ownership_refresh_required', retryable: true),
          StackTrace.empty,
        ),
      ),
      isA<_Passed>(),
    );
    final other = StateError('plain');
    expect(
      captureThrow(() => rethrowSqlAuthorityFailure(other, StackTrace.empty)),
      isA<_Passed>(),
    );
  });
}

class _Passed {
  const _Passed();
}
