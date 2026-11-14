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

/// 실제 티켓. 구현 쪽만 들고 있고, 외부는 opaque 취급한다.
/// 같은 라이브러리라 private 필드에 닿는다.
final class _DirectTicket extends ImportOwnerTicket {
  const _DirectTicket({
    required this.nonce,
    required this.memberId,
    required this.verificationRev,
    required this.purpose,
    required this.sourcePath,
    required this.sourceDigest,
    required this.configRevision,
    required this.issuedElapsedMs,
  });

  final String nonce;
  final String memberId;
  final int verificationRev;
  final ImportPurpose purpose;
  final String sourcePath;
  final String sourceDigest;
  final int configRevision;
  final int issuedElapsedMs;
}

/// 206을 거치지 않는 폰 DB 주인 확인자.
///
/// 확인한 번호는 메모리와 SharedPreferences에 함께 둔다(재시작 뒤에도
/// 가져오기·복원의 주인 대조가 206 없이 되게). 재설치하면 prefs가 지워져
/// null(→ 거절)이 된다. DB 주인 표식(`sync_meta`) 자체는 건드리지 않는다.
///
/// 가져오기·복원 티켓은 프로세스 안의 단일 슬롯에만 둔다(prefs에 남기지
/// 않는다). 재시작·백그라운드 경과·새 확인·개정 변경이면 무효가 된다.
final class DirectKakaoOwner implements LocalOwnerIdentity {
  DirectKakaoOwner({DirectKakaoBackend? backend, String? nativeAppKey, int Function()? nowMs})
      : _backend = backend ?? KakaoSdkBackend(),
        _nativeAppKey = nativeAppKey ?? _envNativeAppKey,
        _nowMs = nowMs ?? _uptimeMs;

  static const _envNativeAppKey = String.fromEnvironment(
    'KAKAO_NATIVE_APP_KEY',
  );

  static const prefsMemberIdKey = 'local_owner_kakao_member_id_v1';

  static final DirectKakaoOwner instance = DirectKakaoOwner();

  /// 일회용 티켓 수명. 진입 허가의 유효기간이지 I/O 상한이 아니다.
  static const Duration maxTicketAge = Duration(minutes: 5);

  /// 만료 판정용 단조 시계. 제품은 기본값(프로세스 가동 시간) 그대로 쓰고,
  /// 시험은 생성자로 덮는다. 정적 가변 필드로 두지 않는다 — 제품 경로가
  /// 시험용 시계를 바꿀 수 없게.
  final int Function() _nowMs;

  static int _uptimeMs() => _uptime.elapsedMilliseconds;

  static final Stopwatch _uptime = Stopwatch()..start();
  static _DirectTicket? _slot;
  static int _verifySeq = 0;

  /// 성공한 직접 확인 횟수(프로세스 내). 스냅샷의 신선도 비교용이다.
  static int get lastVerifySeq => _verifySeq;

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

  /// null이면 사용자 취소. 나머지는 [LocalOwnerFailure] throw(Error는 전파).
  Future<String?> _directMemberIdOrNull() async {
    if (_nativeAppKey.isEmpty) {
      throw const LocalOwnerFailure(
        LocalOwnerFailureKind.notConfigured,
        'kakao_key_missing',
      );
    }
    try {
      await _backend.ensureInitialized(_nativeAppKey);
    } on Exception catch (_) {
      throw const LocalOwnerFailure(
        LocalOwnerFailureKind.unknown,
        'kakao_init_failed',
      );
    }
    try {
      if (await _backend.isKakaoTalkInstalled()) {
        await _backend.loginWithTalk();
      } else {
        await _backend.loginWithAccount();
      }
    } on PlatformException catch (e) {
      if (_isCancel(e)) return null;
      throw const LocalOwnerFailure(
        LocalOwnerFailureKind.unknown,
        'kakao_login_failed',
      );
    } on SocketException catch (_) {
      throw const LocalOwnerFailure(
        LocalOwnerFailureKind.network,
        'kakao_network_failed',
      );
    } on TimeoutException catch (_) {
      throw const LocalOwnerFailure(
        LocalOwnerFailureKind.network,
        'kakao_network_failed',
      );
    } on HttpException catch (_) {
      throw const LocalOwnerFailure(
        LocalOwnerFailureKind.network,
        'kakao_network_failed',
      );
    } on Exception catch (_) {
      // 프로그램 오류(Error 계열)는 일부러 잡지 않는다. 진단에 드러나게 둔다.
      throw const LocalOwnerFailure(
        LocalOwnerFailureKind.unknown,
        'kakao_login_failed',
      );
    }
    final int id;
    try {
      id = await _backend.myMemberId();
    } on SocketException catch (_) {
      throw const LocalOwnerFailure(
        LocalOwnerFailureKind.network,
        'kakao_network_failed',
      );
    } on TimeoutException catch (_) {
      throw const LocalOwnerFailure(
        LocalOwnerFailureKind.network,
        'kakao_network_failed',
      );
    } on HttpException catch (_) {
      throw const LocalOwnerFailure(
        LocalOwnerFailureKind.network,
        'kakao_network_failed',
      );
    } on Exception catch (_) {
      throw const LocalOwnerFailure(
        LocalOwnerFailureKind.unknown,
        'kakao_me_failed',
      );
    }
    if (id <= 0) {
      throw const LocalOwnerFailure(
        LocalOwnerFailureKind.unknown,
        'kakao_me_failed',
      );
    }
    _verifySeq++;
    return '$id';
  }

  @override
  Future<LocalOwnerResult> verify() async {
    final before = await _storedId();
    final String? memberId;
    try {
      memberId = await _directMemberIdOrNull();
    } on LocalOwnerFailure catch (e) {
      return e;
    }
    if (memberId == null) return const LocalOwnerCancelled();
    // 확인 중에 다른 확인이 저장됐으면(동시 실행) 내 결과를 덮어쓰지 않고 버린다.
    if (await _storedId() != before) {
      return const LocalOwnerFailure(
        LocalOwnerFailureKind.unknown,
        'kakao_owner_changed',
      );
    }
    await _storeId(memberId);
    return LocalOwnerVerified(memberId);
  }

  @override
  Future<ImportOwnerTicket?> verifyForImport({
    required ImportPurpose purpose,
    required String sourcePath,
  }) async {
    final before = await _storedId();
    final String? memberId;
    try {
      memberId = await _directMemberIdOrNull();
    } on LocalOwnerFailure {
      rethrow;
    }
    if (memberId == null) return null;
    // 확인 중에 다른 확인이 저장됐으면(동시 실행) 진행하지 않는다.
    if (await _storedId() != before) {
      throw const LocalOwnerFailure(
        LocalOwnerFailureKind.unknown,
        'kakao_owner_changed',
      );
    }
    await _storeId(memberId);
    final String digest;
    try {
      digest = await _sha256HexOf(File(sourcePath));
    } on Exception catch (_) {
      throw const LocalOwnerFailure(
        LocalOwnerFailureKind.unknown,
        'import_source_missing',
      );
    }
    final prefs = await SharedPreferences.getInstance();
    final random = Random.secure();
    final nonce = crypto.sha256
        .convert(List<int>.generate(32, (_) => random.nextInt(256)))
        .toString();
    _slot = _DirectTicket(
      nonce: nonce,
      memberId: memberId,
      verificationRev: _verifySeq,
      purpose: purpose,
      sourcePath: sourcePath,
      sourceDigest: digest,
      configRevision: prefs.getInt('native_config_generation') ?? 0,
      issuedElapsedMs: _nowMs(),
    );
    return _slot;
  }

  /// 티켓을 검증·소모한다. 슬롯 대조·목적·번호·개정·수명·원본을 모두 묶는다.
  /// 비교·소모 구간에 await가 없어 둘로 나뉘지 않는다. 검증에 통과한 티켓만
  /// 소모한다. 실패한 검증·소모된 티켓의 재시도는 새 확인이 필요하다.
  /// [ImportTicketRejected]를 던진다(진입이 사용자 문구로 바꾼다).
  ///
  /// 원본 대조는 진입 경로(entryPath)를 다시 읽어 확인 시점의 바이트와
  /// 비교한다. 스테이징 복사본의 바이트와 비교하지 않는다 — 스테이징은 잠긴
  /// 원본에서 읽어 새로 만드는 과정이라 파일 헤더 카운터 등이 달라질 수 있고,
  /// 그걸 다르면 거절하면 정상 가져오기가 막힌다. 진입 파일 자체가 바뀌면
  /// 여기서 걸린다(같은 파일 잠금 안에서 staging→claim이 이어진다).
  Future<void> claimImportTicket({
    required ImportOwnerTicket ticket,
    required ImportPurpose purpose,
    required String entryPath,
    required String stagedDbPath,
    required String fileOwner,
    required String currentMemberId,
  }) async {
    // 슬롯 자체가 없으면 파일 읽기 전에 noTicket/staleTicket으로 닫는다.
    // 파일 없음과 슬롯 없음이 겹치면 슬롯 없음이 먼저다(대조할 티켓이 없다).
    final earlyPresented = ticket is _DirectTicket ? ticket : null;
    final earlySlot = _slot;
    if (earlySlot == null || earlyPresented == null) {
      throw ImportTicketRejected(
        earlySlot == null
            ? ImportTicketFailure.noTicket
            : ImportTicketFailure.staleTicket,
      );
    }
    final prefs = await SharedPreferences.getInstance();
    final generation = prefs.getInt('native_config_generation') ?? 0;
    late final String entryDigest;
    try {
      entryDigest = await _sha256HexOf(File(entryPath));
    } on Exception catch (_) {
      // 진입 원본을 읽지 못하면 대조 자체가 불가 → 거절(원본 없음 취급).
      throw const ImportTicketRejected(ImportTicketFailure.sourceMismatch);
    }
    if (!File(stagedDbPath).existsSync()) {
      // 실제 가져올 스테이징이 없으면 진행하지 않는다.
      throw const ImportTicketRejected(ImportTicketFailure.sourceMismatch);
    }
    // ---- 원자 구간: 여기부터 슬롯 소모까지 await 없음 ----
    // 외부가 만든 가짜 티켓은 여기서 걸러진다(슬롯의 nonce와 대조 불가).
    final presented = ticket is _DirectTicket ? ticket : null;
    final slot = _slot;
    ImportTicketFailure? reject;
    if (slot == null || presented == null) {
      reject = slot == null
          ? ImportTicketFailure.noTicket
          : ImportTicketFailure.staleTicket;
    } else if (slot.nonce != presented.nonce) {
      // 확인 순번(rev)과 겹쳐 보이지만 남긴다. rev는 "어느 확인"이고 nonce는
      // "어느 티켓 객체"다. 지금은 민팅할 때마다 둘이 함께 바뀌어
      // (_directMemberIdOrNull 성공 시 _verifySeq++ + 같은 호출에서 새 nonce)
      // public API로는 rev는 같고 nonce만 다른 티켓을 만들 수 없지만, 한쪽
      // 의미가 바뀌어도 다른 한쪽이 옛·위조 티켓을 거절하게 둔다.
      reject = ImportTicketFailure.staleTicket;
    } else if (slot.purpose != purpose) {
      reject = ImportTicketFailure.purposeMismatch;
    } else if (slot.memberId != currentMemberId ||
        slot.memberId != fileOwner ||
        slot.memberId != presented.memberId) {
      reject = ImportTicketFailure.memberMismatch;
    } else if (slot.verificationRev != presented.verificationRev) {
      reject = ImportTicketFailure.staleTicket;
    } else if (slot.configRevision != generation) {
      reject = ImportTicketFailure.generationMismatch;
    } else if (_nowMs() - slot.issuedElapsedMs > maxTicketAge.inMilliseconds) {
      reject = ImportTicketFailure.expired;
    } else if (slot.sourcePath != entryPath ||
        slot.sourceDigest != entryDigest) {
      reject = ImportTicketFailure.sourceMismatch;
    }
    if (reject != null) {
      // 검증 실패는 슬롯을 건드리지 않는다. 옛 티켓의 실패가 새 티켓을
      // 소모하지 않고, 같은 티켓의 재시도도 같은 이유로 거절된다.
      throw ImportTicketRejected(reject);
    }
    // 검증 통과분만 소모한다. 이후 단계의 성공·실패와 무관하게 같은 티켓으로
    // 다시 들어올 수 없다(새 확인이 새 티켓을 민다).
    _slot = null;
  }

  static Future<String> _sha256HexOf(File file) async {
    final digest = await crypto.sha256.bind(file.openRead()).first;
    return digest.toString();
  }

  @override
  Future<String?> currentKakaoId() => _storedId();

  /// 확인된 주인을 잊는다(시험·복구용). DB 주인 표식은 건드리지 않는다.
  /// 진행 중 티켓 슬롯도 함께 비운다.
  @visibleForTesting
  Future<void> forgetForTest() async {
    _memberId = null;
    _slot = null;
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(prefsMemberIdKey);
  }

  static bool _isCancel(PlatformException e) {
    if (e.code.toUpperCase().contains('CANCEL')) return true;
    final message = e.message ?? '';
    if (message.toUpperCase().contains('CANCEL')) return true;
    return false;
  }
}
