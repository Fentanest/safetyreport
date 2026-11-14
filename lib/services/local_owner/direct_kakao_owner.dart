/// 206을 거치지 않는 폰 DB 주인 확인의 실제 구현.
///
/// 공식 `kakao_flutter_sdk_user`만 쓴다(자체 OAuth·WebView·토큰 서버 없음).
/// 순서: 카카오톡 로그인 → 안 되면 카카오계정 로그인 → `UserApi.me()`의 id를
/// 숫자 문자열로 쓴다. 주인 확인에는 id만 쓰고 프로필·이메일을 새로
/// 요청하지 않는다. `logout()`·`unlink()`를 부르지 않는다(공유 웹훅 유발).
///
/// 206·`CommunityAuthService`를 import하지도 호출하지도 않는다.
/// 키는 빌드 변수 `KAKAO_NATIVE_APP_KEY`(`--dart-define`)로만 받고,
/// 없으면 [LocalOwnerFailureKind.notConfigured]로 명확히 실패한다.
/// 번호·토큰·키는 로그·예외 문구·보고에 남기지 않는다(고정 문구만 쓴다).
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';
import 'package:kakao_flutter_sdk_user/kakao_flutter_sdk_user.dart'
    as kakao;
import 'package:shared_preferences/shared_preferences.dart';

import 'local_owner_identity.dart';

/// SDK 호출 뒷면. 시험에서는 가짜를 끼운다.
abstract class DirectKakaoBackend {
  Future<void> ensureInitialized(String nativeAppKey);
  Future<bool> isKakaoTalkInstalled();
  Future<void> loginWithTalk();
  Future<void> loginWithAccount();

  /// `UserApi.me()`의 회원번호. 프로필·이메일을 추가로 요청하지 않는다.
  Future<int> myMemberId();
}

/// 실제 카카오 SDK 뒷면.
final class KakaoSdkBackend implements DirectKakaoBackend {
  bool _ready = false;
  Future<void>? _starting;

  @override
  Future<void> ensureInitialized(String nativeAppKey) async {
    if (_ready) return;
    final starting = _starting;
    if (starting != null) {
      await starting;
      return;
    }
    final job = kakao.KakaoSdk.init(nativeAppKey: nativeAppKey);
    _starting = job;
    try {
      await job;
      _ready = true;
    } finally {
      _starting = null;
    }
  }

  @override
  Future<bool> isKakaoTalkInstalled() => kakao.isKakaoTalkInstalled();

  @override
  Future<void> loginWithTalk() async {
    await kakao.UserApi.instance.loginWithKakaoTalk();
  }

  @override
  Future<void> loginWithAccount() async {
    await kakao.UserApi.instance.loginWithKakaoAccount();
  }

  @override
  Future<int> myMemberId() async {
    final user = await kakao.UserApi.instance.me();
    return user.id;
  }
}

/// 206을 거치지 않는 폰 DB 주인 확인자.
///
/// 확인한 번호는 메모리와 SharedPreferences에 함께 둔다(재시작 뒤에도
/// 가져오기·복원의 주인 대조가 206 없이 되게). 재설치하면 prefs가 지워져
/// null(→ 거절)이 된다. DB 주인 표식(`sync_meta`) 자체는 건드리지 않는다.
final class DirectKakaoOwner implements LocalOwnerIdentity {
  DirectKakaoOwner({DirectKakaoBackend? backend, String? nativeAppKey})
      : _backend = backend ?? KakaoSdkBackend(),
        _nativeAppKey = nativeAppKey ?? _envNativeAppKey;

  static const _envNativeAppKey = String.fromEnvironment(
    'KAKAO_NATIVE_APP_KEY',
  );

  static const prefsMemberIdKey = 'local_owner_kakao_member_id_v1';

  /// 직전 직접 확인이 남긴 가져오기·복원 일회용 티켓. 확인 때 만들고
  /// 진입 1회가 성공하면 지운다. FLOW가 만들거나 재사용할 수 없다.
  static const prefsTicketKey = 'local_owner_import_ticket_v1';
  static const prefsTicketOwnerKey = 'local_owner_import_ticket_owner_v1';
  static const prefsTicketGenKey = 'local_owner_import_ticket_gen_v1';

  static final DirectKakaoOwner instance = DirectKakaoOwner();

  final DirectKakaoBackend _backend;
  final String _nativeAppKey;
  String? _memberId;

  Future<String?> _storedId() async {
    final memory = _memberId;
    if (memory != null && memory.isNotEmpty) return memory;
    final prefs = await SharedPreferences.getInstance();
    final stored = prefs.getString(prefsMemberIdKey);
    if (stored == null || stored.isEmpty) return null;
    _memberId = stored;
    return stored;
  }

  Future<void> _storeId(String memberId) async {
    _memberId = memberId;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(prefsMemberIdKey, memberId);
  }

  /// 직전 직접 확인의 일회용 티켓(번호+개정+난수). 없으면 null.
  /// 가져오기·복원 진입이 검증·소모한다.
  Future<({String nonce, String memberId, int generation})?> peekImportTicket() async {
    final prefs = await SharedPreferences.getInstance();
    final nonce = prefs.getString(prefsTicketKey);
    final memberId = prefs.getString(prefsTicketOwnerKey);
    final generation = prefs.getInt(prefsTicketGenKey);
    if (nonce == null ||
        nonce.isEmpty ||
        memberId == null ||
        memberId.isEmpty ||
        generation == null) {
      return null;
    }
    return (nonce: nonce, memberId: memberId, generation: generation);
  }

  /// 가져오기·복원 1회가 성공하면 티켓을 소모한다. 다음 진입은 새 확인이 필요.
  Future<void> consumeImportTicket() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(prefsTicketKey);
    await prefs.remove(prefsTicketOwnerKey);
    await prefs.remove(prefsTicketGenKey);
  }

  /// 확인 성공 때 일회용 티켓을 민다. 번호·개정·난수를 묶는다.
  Future<void> _mintImportTicket(String memberId) async {
    final prefs = await SharedPreferences.getInstance();
    final random = Random.secure();
    final nonce = crypto.sha256
        .convert(List<int>.generate(32, (_) => random.nextInt(256)))
        .toString();
    await prefs.setString(prefsTicketKey, nonce);
    await prefs.setString(prefsTicketOwnerKey, memberId);
    await prefs.setInt(
      prefsTicketGenKey,
      prefs.getInt('native_config_generation') ?? 0,
    );
  }

  @override
  Future<LocalOwnerResult> verify() async {
    if (_nativeAppKey.isEmpty) {
      return const LocalOwnerFailure(
        LocalOwnerFailureKind.notConfigured,
        'kakao_key_missing',
      );
    }
    try {
      await _backend.ensureInitialized(_nativeAppKey);
    } on Exception catch (_) {
      return const LocalOwnerFailure(
        LocalOwnerFailureKind.unknown,
        'kakao_init_failed',
      );
    }
    final before = await _storedId();
    try {
      if (await _backend.isKakaoTalkInstalled()) {
        await _backend.loginWithTalk();
      } else {
        await _backend.loginWithAccount();
      }
    } on PlatformException catch (e) {
      if (_isCancel(e)) return const LocalOwnerCancelled();
      return const LocalOwnerFailure(
        LocalOwnerFailureKind.unknown,
        'kakao_login_failed',
      );
    } on SocketException catch (_) {
      return const LocalOwnerFailure(
        LocalOwnerFailureKind.network,
        'kakao_network_failed',
      );
    } on TimeoutException catch (_) {
      return const LocalOwnerFailure(
        LocalOwnerFailureKind.network,
        'kakao_network_failed',
      );
    } on HttpException catch (_) {
      return const LocalOwnerFailure(
        LocalOwnerFailureKind.network,
        'kakao_network_failed',
      );
    } on Exception catch (_) {
      // 프로그램 오류(Error 계열)는 일부러 잡지 않는다. 진단에 드러나게 둔다.
      return const LocalOwnerFailure(
        LocalOwnerFailureKind.unknown,
        'kakao_login_failed',
      );
    }
    final int id;
    try {
      id = await _backend.myMemberId();
    } on SocketException catch (_) {
      return const LocalOwnerFailure(
        LocalOwnerFailureKind.network,
        'kakao_network_failed',
      );
    } on TimeoutException catch (_) {
      return const LocalOwnerFailure(
        LocalOwnerFailureKind.network,
        'kakao_network_failed',
      );
    } on HttpException catch (_) {
      return const LocalOwnerFailure(
        LocalOwnerFailureKind.network,
        'kakao_network_failed',
      );
    } on Exception catch (_) {
      return const LocalOwnerFailure(
        LocalOwnerFailureKind.unknown,
        'kakao_me_failed',
      );
    }
    if (id <= 0) {
      return const LocalOwnerFailure(
        LocalOwnerFailureKind.unknown,
        'kakao_me_failed',
      );
    }
    final memberId = '$id';
    // 확인 중에 다른 확인이 저장됐으면(동시 실행) 내 결과를 덮어쓰지 않고 버린다.
    if (await _storedId() != before) {
      return const LocalOwnerFailure(
        LocalOwnerFailureKind.unknown,
        'kakao_owner_changed',
      );
    }
    await _storeId(memberId);
    // 가져오기·복원 1회분의 일회용 티켓을 민다. 번호·개정·난수를 묶는다.
    await _mintImportTicket(memberId);
    return LocalOwnerVerified(memberId);
  }

  @override
  Future<String?> currentKakaoId() => _storedId();

  /// 확인된 주인을 잊는다(시험·복구용). DB 주인 표식은 건드리지 않는다.
  @visibleForTesting
  Future<void> forgetForTest() async {
    _memberId = null;
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(prefsMemberIdKey);
    await consumeImportTicket();
  }

  static bool _isCancel(PlatformException e) {
    if (e.code.toUpperCase().contains('CANCEL')) return true;
    final message = e.message ?? '';
    if (message.toUpperCase().contains('CANCEL')) return true;
    return false;
  }
}
