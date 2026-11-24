// Setup screen wording for a failed phone-data owner check (direct Kakao).
import '../../community/diagnostics/runtime_diagnostics.dart';
import 'local_owner_identity.dart';

/// The message for [kind]. A missing Kakao native app key
/// ([LocalOwnerFailureKind.notConfigured]) is an app/build setting error that a
/// retry never fixes: it is told as such and recorded as the
/// `local_owner_not_configured` diagnostic. Release and debug packaging refuse a
/// build without the key (android/app/build.gradle.kts), so this is a guard,
/// not a normal path.
String reportOwnerFailure(LocalOwnerFailureKind kind) {
  switch (kind) {
    case LocalOwnerFailureKind.network:
      return '카카오에 연결하지 못했어요. 네트워크를 확인하고 다시 눌러 주세요.';
    case LocalOwnerFailureKind.unavailable:
      return '카카오 로그인을 지금 쓸 수 없어요. 다시 눌러 주세요.';
    case LocalOwnerFailureKind.notConfigured:
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.owner,
        RuntimeDiagStage.error,
        code: 'local_owner_not_configured',
      );
      return '앱 설정 오류로 카카오 확인을 할 수 없어요. 다시 눌러도 풀리지 않아요. '
          '앱을 최신 버전으로 업데이트해 주세요.';
    case LocalOwnerFailureKind.scopeChanged:
      return '로그인하는 동안 계정이나 자료가 바뀌었어요. 다시 확인해 주세요.';
    case LocalOwnerFailureKind.unknown:
      return '카카오 계정을 확인하지 못했어요. 다시 로그인해 주세요.';
  }
}
