import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../services/app_prefs_keys.dart';

/// 서버(206)가 공유를 허용한 상태인가. 실제 판정은 UPLOAD·CONTROL 갈래가 넣는다.
///
/// - `allowed`: 서버가 유효한 동의·연결을 확인함.
/// - `denied`: 서버가 동의 없음·철회·정지를 확인함.
/// - `unknown`: 서버에 묻지 않았거나(미선택), 확인할 수 없음(오류·세션 없음).
enum SharingServerDecision { allowed, denied, unknown }

/// 공유 상태 판정 결과.
///
/// [mayQueryServer]가 false면 서버(206)에 물어서는 안 된다. 미선택 폰의
/// 206 요청·공유 worker 예약·native 제어 시작을 막는 유일한 문이다.
/// 로컬 표시만으로 업로드를 허용하지 않는다. [isSharingActive]는 서버 허용이
/// 함께 있어야 true다.
class SharingStatus {
  const SharingStatus({required this.mayQueryServer, required this.server});

  final bool mayQueryServer;
  final SharingServerDecision server;

  bool get isSharingActive =>
      mayQueryServer && server == SharingServerDecision.allowed;

  @override
  String toString() =>
      'SharingStatus(mayQueryServer: $mayQueryServer, server: $server)';
}

/// 서버 허용 확인. 206 status·consent·connection을 읽는 쪽(UPLOAD·CONTROL)이
/// 실제 구현을 넣는다. 네트워크·세션 오류는 [check]가
/// [SharingServerDecision.unknown]으로 바꾸어 fail-closed로 둔다.
typedef SharingServerCheck = Future<SharingServerDecision> Function();

/// "이 폰이 공유를 선택했고 서버가 허용한 상태인가"의 단일 판정.
///
/// 로컬에는 "연동을 선택했는가 / 전에 유효 동의가 있었는가"만 둔다. 이 표시로
/// 업로드 권한을 대신하지 않는다(설계 §4의 동의 상태 원천: 서버가 정본).
/// 미선택이면 206 요청·공유 worker 예약·native 제어 bootstrap을 시작하지
/// 않는다 — 이 서비스의 [mayQueryServer]/[check]가 그 판단의 유일한 입구다.
///
/// 기존 동의 사용자(업데이트만으로 재동의 없음)는 [priorConsentEvidence]로
/// 이미 있던 동의 증거(예: ConsentHistory)를 읽는다. 값을 전부 ok로 바꾸는
/// migration은 하지 않는다.
class SharingStatusService {
  SharingStatusService({
    SharingServerCheck? serverCheck,
    Future<bool> Function()? priorConsentEvidence,
  }) : _serverCheck = serverCheck,
       _priorConsentEvidence = priorConsentEvidence;

  final SharingServerCheck? _serverCheck;
  final Future<bool> Function()? _priorConsentEvidence;

  /// 사용자가 지도 탭의 "자료 공유" 버튼으로 연동을 선택했는가.
  Future<bool> isSharingSelected() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(AppPrefsKeys.sharingSelected) ?? false;
  }

  /// 서버가 유효 동의를 확인한 적이 있어 기록했는가.
  Future<bool> hadValidConsent() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(AppPrefsKeys.sharingHadValidConsent) ?? false;
  }

  /// 서버(206)에 물어도 되는가. 선택했거나, 전에 유효 동의가 있었을 때만 true.
  /// 로컬 증거를 읽지 못하면 예외를 그대로 낸다 — 조용히 false로 덮지 않는다.
  /// 호출자는 DB 고장 보호(다른 주인·격리·파일 손상)의 기존 경로로 다룬다.
  Future<bool> mayQueryServer() async {
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool(AppPrefsKeys.sharingSelected) == true) return true;
    if (prefs.getBool(AppPrefsKeys.sharingHadValidConsent) == true) {
      return true;
    }
    final evidence = _priorConsentEvidence;
    if (evidence == null) return false;
    return evidence();
  }

  /// 지도 탭의 공유 버튼을 눌러 연동을 선택했음을 기록한다. 해제는 없다
  /// (앱 안에 연동 끊기 버튼을 만들지 않음 — 철회는 서버가 판단한다).
  Future<void> markSharingSelected() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(AppPrefsKeys.sharingSelected, true);
  }

  /// 서버가 유효 동의를 확인했음을 기록한다. 공유 설정 흐름에서만 부른다.
  Future<void> markHadValidConsent() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(AppPrefsKeys.sharingHadValidConsent, true);
  }

  /// 단일 판정. [mayQueryServer]가 false면 [_serverCheck]을 부르지 않고
  /// `(false, unknown)`을 돌려준다. 서버 확인 오류도 `unknown`으로 바꾸어
  /// fail-closed로 둔다 — 어느 경우에도 로컬 표시만으로 true가 되지 않는다.
  Future<SharingStatus> check() async {
    final mayQuery = await mayQueryServer();
    if (!mayQuery) {
      return const SharingStatus(
        mayQueryServer: false,
        server: SharingServerDecision.unknown,
      );
    }
    final serverCheck = _serverCheck;
    if (serverCheck == null) {
      return const SharingStatus(
        mayQueryServer: true,
        server: SharingServerDecision.unknown,
      );
    }
    try {
      final decision = await serverCheck();
      return SharingStatus(mayQueryServer: true, server: decision);
    } catch (_) {
      return const SharingStatus(
        mayQueryServer: true,
        server: SharingServerDecision.unknown,
      );
    }
  }

  /// 공유가 실제로 동작해도 되는가(선택 + 서버 허용). UPLOAD·CONTROL 갈래가
  /// worker 예약·native 제어 시작 전에 부른다.
  Future<bool> isSharingActive() async => (await check()).isSharingActive;

  /// 시험에서만: 이 인스턴스의 판정에 쓰는 선택 기록을 지운다.
  @visibleForTesting
  static Future<void> clearForTest() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(AppPrefsKeys.sharingSelected);
    await prefs.remove(AppPrefsKeys.sharingHadValidConsent);
  }
}
