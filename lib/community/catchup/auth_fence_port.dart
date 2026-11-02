// 공통 인증 세대 계약의 **소비 쪽 포트** (정본: .team/reports/auth-fence-astra.md §4,
// sha 앞 2d1fc60cf4828f2e).
//
// 공통 서비스(AuthCommitFence)와 인증 전환 producer는 sol-m3a가 `feat/2.7.0-authfence`에서
// 구현한다. 이 파일은 그 API 모양(§4)의 인터페이스일 뿐 구현이 아니다 — 그 브랜치가 병합되면
// 이 포트를 실제 서비스 어댑터로 교체한다. 외부 세션은 tx **밖**에서 captureTicket으로 한 번만
// 읽고, tx 안에서는 SQL만으로 ticket을 검증한다(checkInTx).
library;

import 'package:sqflite/sqflite.dart' show DatabaseExecutor;

/// phase: stable | transitioning | logged_out | reauth_required
class AuthPhase {
  static const stable = 'stable';
  static const transitioning = 'transitioning';
  static const loggedOut = 'logged_out';
  static const reauthRequired = 'reauth_required';
}

/// tx 밖에서 읽은 외부 세션 snapshot (secure storage의 owner/login tag).
class AuthSessionIdentity {
  const AuthSessionIdentity({
    required this.owner,
    required this.loginInstance,
    this.usable = true,
  });
  final String owner;
  final String loginInstance;
  final bool usable;
}

/// 외부 세션 reader. **tx 안에서 호출하지 않는다.** null = 세션 없음/읽기 불가.
abstract class AuthSessionReader {
  Future<AuthSessionIdentity?> readIdentity();
}

/// 제품 기본값: login_instance tag를 결합한 session producer가 없으므로 항상 unavailable.
class UnavailableAuthSessionReader implements AuthSessionReader {
  const UnavailableAuthSessionReader();
  @override
  Future<AuthSessionIdentity?> readIdentity() async => null;
}

/// 공통 불변 ticket — 모든 필수값 non-null.
class AuthTicket {
  const AuthTicket({
    required this.dbUuid,
    required this.authGeneration,
    required this.ownerId,
    required this.loginInstance,
    this.scope = const {},
  });
  final String dbUuid;
  final int authGeneration;
  final String ownerId;
  final String loginInstance;
  final Map<String, Object?> scope;
}

/// captureTicket 실패: 권한 공급 없음·형식 오류·세션 불일치·전환 중. 업무 쓰기 0, typed Wait.
class AuthUnavailable implements Exception {
  const AuthUnavailable(this.reason);
  final String reason; // auth_fence_unavailable | owner_unknown | auth_session_mismatch | stale_auth | ...
  @override
  String toString() => 'AuthUnavailable($reason)';
}

/// tx 안 검증 실패 → 전체 rollback.
class AuthStale implements Exception {
  const AuthStale(this.reason);
  final String reason;
  @override
  String toString() => 'AuthStale($reason)';
}


/// 소비 쪽 포트. 실제 구현은 공통 서비스(sol-m3a)가 제공한다.
abstract class AuthFencePort {
  /// tx 밖: 외부 세션 snapshot + 별도 짧은 DB 읽기. owner와 login_instance를 한 번에 고정.
  /// 실패는 [AuthUnavailable].
  Future<AuthTicket> captureTicket(
    AuthSessionReader reader, {
    Map<String, Object?> scope,
  });

  /// sqlOnly(requireAuthInTx): 같은 executor의 SQL만 사용한다. null = 통과, 아니면 사유.
  /// 외부 세션·HTTP·MethodChannel·새 transaction 호출 금지.
  Future<String?> checkInTx(DatabaseExecutor tx, AuthTicket ticket);
}

/// 공통 서비스가 공급되지 않은 제품 기본값: 항상 unavailable → v3 branch는 쓰기 전에 대기한다.
/// (임의 bool/null==null/0세대 fallback을 만들지 않는다.)
class UnavailableAuthFence implements AuthFencePort {
  const UnavailableAuthFence();
  @override
  Future<AuthTicket> captureTicket(
    AuthSessionReader reader, {
    Map<String, Object?> scope = const {},
  }) async => throw const AuthUnavailable('auth_fence_unavailable');

  @override
  Future<String?> checkInTx(DatabaseExecutor tx, AuthTicket ticket) async =>
      'auth_fence_unavailable';
}
