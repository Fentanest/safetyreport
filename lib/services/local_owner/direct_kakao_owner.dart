library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:kakao_flutter_sdk_user/kakao_flutter_sdk_user.dart' as kakao;
import 'package:shared_preferences/shared_preferences.dart';

import '../app_prefs_keys.dart';
import '../app_storage_scope.dart';
import '../../community/diagnostics/runtime_diagnostics.dart';
import '../file_storage.dart';
import '../local_db_service.dart';
import '../standalone_auth_service.dart';
import 'local_owner_identity.dart';
import 'restore_token_holder.dart';

/// SDK 호출 뒷면. 시험에서는 가짜를 끼운다.
abstract class DirectKakaoBackend {
  Future<void> ensureInitialized(String nativeAppKey);
  Future<bool> isKakaoTalkInstalled();
  Future<kakao.OAuthToken> login(KakaoLoginMethod method, String nonce);
  Future<LocalOwnerAccount> account(
    kakao.OAuthToken token,
    KakaoLoginMethod method,
  );
}

const _kakaoEmailLabel = r'[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?';
final _kakaoEmailShape = RegExp(
  r'^([A-Za-z0-9][A-Za-z0-9._+%-]{0,63})@'
  '($_kakaoEmailLabel(?:\\.$_kakaoEmailLabel)+)\$',
);

/// 표시 전용 카카오 이메일 가림. 저장·주인/계정 대조·서버 전송에 쓰지 않는다.
/// 규칙: 정규식 불일치 시 null. 로컬부 2자 이하 `***`, 3~4자 앞 2글자+`***`,
/// 5자 이상 앞 3글자+`***`. 도메인은 마지막 `.` 기준 host 1자 이하면 `***`+tld,
/// 2자 이상이면 첫 글자+`***`+tld. 원문·전체 도메인은 노출하지 않는다.
String? maskKakaoEmail(String? email) {
  if (email == null || email.length > 254) return null;
  final match = _kakaoEmailShape.firstMatch(email);
  if (match == null) return null;
  final local = match[1]!;
  final domain = match[2]!;
  final String maskedLocal;
  if (local.length <= 2) {
    maskedLocal = '***';
  } else if (local.length <= 4) {
    maskedLocal = '${local.substring(0, 2)}***';
  } else {
    maskedLocal = '${local.substring(0, 3)}***';
  }
  final dot = domain.lastIndexOf('.');
  final host = domain.substring(0, dot);
  final tld = domain.substring(dot);
  final String maskedDomain;
  if (host.length <= 1) {
    maskedDomain = '***$tld';
  } else {
    maskedDomain = '${host[0]}***$tld';
  }
  return '$maskedLocal@$maskedDomain';
}

/// 실제 카카오 SDK 뒷면.
final class KakaoSdkBackend implements DirectKakaoBackend {
  bool _ready = false;
  Future<void>? _starting;
  static final _tokens = _MemoryKakaoTokens();

  @override
  Future<void> ensureInitialized(String nativeAppKey) async {
    if (_ready) return;
    final starting = _starting;
    if (starting != null) {
      await starting;
      return;
    }
    final job = kakao.KakaoSdk.init(
      nativeAppKey: nativeAppKey,
      loggingEnabled: false,
    );
    _starting = job;
    try {
      await job;
      kakao.TokenManagerProvider.instance.manager = _tokens;
      _ready = true;
    } finally {
      _starting = null;
    }
  }

  @override
  Future<bool> isKakaoTalkInstalled() => kakao.isKakaoTalkInstalled();

  @override
  Future<kakao.OAuthToken> login(KakaoLoginMethod method, String nonce) async {
    try {
      return await switch (method) {
        KakaoLoginMethod.talk => kakao.UserApi.instance.loginWithKakaoTalk(
          nonce: nonce,
        ),
        KakaoLoginMethod.account =>
          kakao.UserApi.instance.loginWithKakaoAccount(
            prompts: const [kakao.Prompt.login],
            nonce: nonce,
          ),
      };
    } finally {
      await _tokens.clear();
    }
  }

  @override
  Future<LocalOwnerAccount> account(
    kakao.OAuthToken token,
    KakaoLoginMethod method,
  ) async {
    final user = await kakao.UserApi(
      client: _KakaoSessionClient(token.accessToken),
    ).me(properties: const ['kakao_account.email']);
    final account = user.kakaoAccount;
    final email =
        account?.emailNeedsAgreement == true ||
            account?.isEmailValid == false ||
            account?.isEmailVerified == false
        ? null
        : account?.email;
    // 실명은 UI로 새어 나가지 않도록 저장하지 않는다. nickname은 항상 null이며
    // maskedEmail·memberId만 확인 대화상자에 쓴다. 둘 다 저장·주인/계정 대조·
    // 서버 전송에 쓰지 않고 표시 전용이다(대조는 memberId 숫자 문자열만 사용).
    final safeEmail = maskKakaoEmail(email);
    return LocalOwnerAccount(
      memberId: '${user.id}',
      method: method,
      nickname: null,
      maskedEmail: safeEmail,
    );
  }
}

/// SDK login always writes to its manager. Keep that unaccepted token only
/// in memory until the login call returns.
final class _MemoryKakaoTokens implements kakao.TokenManager {
  kakao.OAuthToken? _token;

  @override
  Future<void> setToken(kakao.OAuthToken token) async {
    _token = token;
  }

  @override
  Future<kakao.OAuthToken?> getToken() async => _token;

  @override
  Future<void> clear() async {
    _token = null;
  }
}

/// Pin me() to the token returned by this login, bypassing the SDK interceptor
/// that reads the mutable token slot and may implicitly refresh it.
final class _KakaoSessionClient extends kakao.KakaoDioHttpClient {
  _KakaoSessionClient(this._accessToken);

  final String _accessToken;

  @override
  Future<kakao.KakaoResponse> get(
    String path, {
    Map<String, dynamic>? queryParameters,
    Map<String, dynamic>? headers,
  }) => super.get(
    'https://${kakao.KakaoSdk.hosts.kapi}$path',
    queryParameters: queryParameters,
    headers: {
      ...?headers,
      'KA': kakao.KakaoSdk.platformInfo.kaHeader,
      'Authorization': 'Bearer $_accessToken',
    },
  );
}

/// Credentials from the exact login the user confirmed. They are never read
/// from the SDK's mutable token slot. GoTrue verifies the ID token.
final class KakaoOwnerCredential {
  const KakaoOwnerCredential._(
    this.memberId,
    this.idToken,
    this.accessToken,
    this.nonce,
    this.expiresAt,
  );

  final String memberId;
  final String? idToken;
  final String accessToken;
  final String nonce;
  final DateTime expiresAt;

  bool get hasExchangeTokens =>
      (idToken?.isNotEmpty ?? false) &&
      accessToken.isNotEmpty &&
      nonce.isNotEmpty &&
      expiresAt.millisecondsSinceEpoch > 0;

  String get reference => _reference(_encode());

  static String _reference(String encoded) =>
      crypto.sha256.convert(utf8.encode(encoded)).toString();

  String _encode() => jsonEncode({
    'member': memberId,
    'id_token': idToken,
    'access_token': accessToken,
    'nonce': nonce,
    'expires_at': expiresAt.millisecondsSinceEpoch,
  });

  static KakaoOwnerCredential? _decode(String? value) {
    if (value == null) return null;
    final Object? data;
    try {
      data = jsonDecode(value);
    } on FormatException {
      throw const FormatException('local_owner_credential');
    }
    if (data
        case {
          'member': final String member,
          'id_token': final String? token,
          'access_token': final String access,
          'nonce': final String nonce,
          'expires_at': final int expiry,
        }
        when RegExp(r'^[1-9][0-9]{0,19}$').hasMatch(member) &&
            expiry >= 0 &&
            expiry <= 8640000000000000) {
      return KakaoOwnerCredential._(
        member,
        token,
        access,
        nonce,
        DateTime.fromMillisecondsSinceEpoch(expiry),
      );
    }
    throw const FormatException('local_owner_credential');
  }
}

/// One directly authenticated account. This value has no publication authority.
final class KakaoOwnerCandidate {
  KakaoOwnerCandidate._(
    this.account,
    this.credential,
    this._isCurrent,
    this._selectionCurrent,
    this._issuer, {
    this.usedServerNonce = false,
    String? restoreIdToken,
  }) : _restoreIdToken = restoreIdToken;

  final LocalOwnerAccount account;
  final KakaoOwnerCredential credential;
  final Future<bool> Function() _isCurrent;
  final bool Function() _selectionCurrent;
  final DirectKakaoOwner _issuer;

  /// 서버 복원용 1회용 nonce 로 로그인했는가. 이 후보의 [credential] 에는 교환용
  /// 토큰이 없으므로 일반 `accept` 로도 보안 저장소에 쓸 수 없다.
  final bool usedServerNonce;

  /// 복원 흐름에서만 쓰는 메모리 전용 id_token(서버 nonce 로그인 결과).
  final String? _restoreIdToken;

  // The DB is deliberately reopened under the exchange lease. The transition
  // checks its file/settings separately after that reopen.
  bool get selectionCurrent => _selectionCurrent();

  Future<bool> isCurrent() => _isCurrent();

  /// 카카오 로그인이 발급한 OIDC id_token. 서버 복원처럼 메모리에서만 쓰는
  /// 흐름은 이 값을 복사해 두고 쓰고 나면 즉시 지운다(디스크 저장 금지).
  /// 서버 nonce 로그인은 교환용 자격 대신 이 메모리 값만 돌려준다.
  String? get idToken =>
      usedServerNonce ? _restoreIdToken : credential.idToken;
}

final class _ConfirmedOwner extends LocalOwnerVerified {
  _ConfirmedOwner(this.issuer, this.candidate)
    : super(candidate.account.memberId);

  final DirectKakaoOwner issuer;
  final KakaoOwnerCandidate candidate;
}

typedef _OwnerSettings = ({
  int generation,
  int officialGeneration,
  String epoch,
  String? username,
  String? member,
  String? ownerRevision,
});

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
    required this.ownerRevision,
    required this.issuedElapsedMs,
  });

  final String nonce;
  final String memberId;
  final int verificationRev;
  final ImportPurpose purpose;
  final String sourcePath;
  final String sourceDigest;
  final int configRevision;
  final String? ownerRevision;
  final int issuedElapsedMs;
}

/// 206을 거치지 않는 폰 DB 주인 확인자.
///
/// 수락한 번호와 자격은 하나의 보호 저장 값에 둔다. 구판에서 확인한 번호는
/// 자격 없이 계속 읽는다. DB 주인 표식(`sync_meta`)은 호출자가 관리한다.
///
/// 가져오기·복원 티켓은 프로세스 안의 단일 슬롯에만 둔다(prefs에 남기지
/// 않는다). 재시작·백그라운드 경과·새 확인·개정 변경이면 무효가 된다.
final class DirectKakaoOwner implements LocalOwnerIdentity {
  DirectKakaoOwner({
    DirectKakaoBackend? backend,
    String? nativeAppKey,
    int Function()? nowMs,
    FlutterSecureStorage? storage,
    Future<String?> Function()? readCommittedOwner,
  }) : _backend = backend ?? KakaoSdkBackend(),
       _nativeAppKey = nativeAppKey ?? _envNativeAppKey,
       _nowMs = nowMs ?? _uptimeMs,
       _readCommittedOwner = readCommittedOwner ?? LocalDbService.dbOwner,
       _storage =
           storage ??
           const FlutterSecureStorage(
             aOptions: appSecureStorageOptions,
             iOptions: appIosSecureStorageOptions,
           );

  static const _envNativeAppKey = String.fromEnvironment(
    'KAKAO_NATIVE_APP_KEY',
  );

  static const prefsMemberIdKey = 'local_owner_kakao_member_id_v1';

  static const _acceptedKey = 'local_owner_kakao_accepted_v1';
  static const _preparedKey = 'local_owner_kakao_change_v1:';
  static const prefsOwnerRevisionKey = 'local_owner_change_revision_v1';

  /// Stable identity of the accepted direct marker, from a strict storage snapshot.
  static ({String member, String nonce})? acceptedMarker(
    Map<String, String> values,
  ) {
    final credential = KakaoOwnerCredential._decode(values[_acceptedKey]);
    return credential == null
        ? null
        : (member: credential.memberId, nonce: credential.nonce);
  }

  static bool hasPreparedMarker(Map<String, String> values) =>
      values.keys.any((key) => key.startsWith(_preparedKey));

  Future<String?> readAcceptedReference() async {
    final raw = await _storage.read(key: _acceptedKey);
    if (raw == null) return null;
    KakaoOwnerCredential._decode(raw);
    return KakaoOwnerCredential._reference(raw);
  }

  Future<T> withChangeCandidate<T>(
    KakaoOwnerCandidate candidate,
    Future<T> Function() action,
  ) async {
    if (_accepting ||
        !identical(candidate._issuer, this) ||
        !candidate.selectionCurrent) {
      throw const LocalOwnerFailure(LocalOwnerFailureKind.scopeChanged);
    }
    _accepting = true;
    try {
      return await action();
    } finally {
      _accepting = false;
    }
  }

  /// Accept only an explicit confirmation issued by this direct login owner.
  /// The committed DB recovery validates the physical marker under its lease.
  Future<bool> withRecoveryConfirmation(
    LocalOwnerVerified result,
    Future<void> Function() action,
  ) async {
    if (result is! _ConfirmedOwner ||
        !identical(result.issuer, this) ||
        !await result.candidate.isCurrent()) {
      return false;
    }
    return withChangeCandidate(result.candidate, () async {
      await action();
      return true;
    });
  }

  /// 서버 복원 진입용 확인. 주인 표식(`recordOwner`)만 남기고 로그인 자격
  /// (id_token·access_token)은 어디에도 저장하지 않는다. 복원에 쓰는 id_token 은
  /// 호출자가 메모리 홀더에만 두고 끝나면 지운다.
  ///
  /// F1: 복원 경로로 확인한 주인도 일반 경로와 같은 「확인된 주인」 표식
  /// (`prefsMemberIdKey`)을 남긴다. 그러지 않으면 `currentKakaoId()` 가 null 이라
  /// 두 화면 첫 실행에서 둘째 화면이 같은 주인을 확인하지 못하고 다시 로그인한다.
  /// 토큰·nonce 는 절대 쓰지 않는다.
  Future<bool> acceptForRestore(
    LocalOwnerVerified result, {
    required Future<bool> Function() current,
    Future<bool> Function()? recordOwner,
  }) async {
    if (_accepting ||
        result is! _ConfirmedOwner ||
        !identical(result.issuer, this)) {
      _lastLoginIdToken.clear();
      return false;
    }
    final candidate = result.candidate;
    final memberId = candidate.account.memberId;
    _accepting = true;
    try {
      if (!await candidate.isCurrent() || !await current()) {
        _lastLoginIdToken.clear();
        return false;
      }
      if (!await _recordRestoreOwnerMarker(
        memberId: memberId,
        recordOwner: recordOwner,
      )) {
        _lastLoginIdToken.clear();
        return false;
      }
      invalidateOwnerConfirmations();
      return true;
    } catch (_) {
      // 예외가 나도 이 경로가 방금 로그인한 id_token 을 메모리에 남기지 않는다.
      _lastLoginIdToken.clear();
      rethrow;
    } finally {
      _accepting = false;
    }
  }

  /// 복원 확인 경로(`acceptForRestore`·서버 nonce `accept`)가 「확인된 주인 번호」
  /// 표식을 같은 규칙으로 남긴다. 다른 회원의 옛 교환 자격만 지우고 표식을 쓴 뒤
  /// 주인 변경과 같이 `includeOwnerPreferences: true` 로 디스크에 확정한다.
  /// [recordOwner] 가 false 를 돌려주면 표식과 지운 자격을 호출 전 상태로 되돌려
  /// 확정하고 false 를 돌려준다. 예외를 던지면 권위 있는 DB 주인을 다시 읽어,
  /// 이 회원이 이미 커밋됐으면 표식과 자격을 남기고, 아니면 되돌린 뒤 예외를 다시 던진다.
  Future<bool> _recordRestoreOwnerMarker({
    required String memberId,
    required Future<bool> Function()? recordOwner,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final previousMember = prefs.getString(prefsMemberIdKey);
    // 다른 회원의 옛 교환 자격이 남아 있으면 currentKakaoId() 가 그 회원을
    // 돌려주므로 지운다. 같은 회원의 기존 자격은 유효하므로 그대로 둔다.
    final String? previousAccepted = await _storage.read(key: _acceptedKey);
    final removedAccepted = await _clearForeignAcceptedCredential(
      previousAccepted,
      memberId,
    );
    await prefs.setString(prefsMemberIdKey, memberId);
    await PrivateFiles.commitOwnerCredentials(
      appSecureStorageNamespace,
      includeOwnerPreferences: true,
    );
    if (recordOwner == null) return true;
    bool recorded;
    try {
      recorded = await recordOwner();
    } catch (_) {
      // DB 에 이 회원이 이미 커밋된 뒤 플랫폼 응답만 끊긴 경우(acknowledgement
      // loss)에는 표식을 되돌리면 DB 주인과 어긋나 다음 실행에서 격리된다.
      // 권위 있는 DB 주인을 다시 읽어 이 회원이면 표식을 남긴다.
      if (await _isCommittedOwner(memberId)) {
        invalidateOwnerConfirmations();
      } else {
        await _rollbackRestoreOwnerMarker(
          previousMember: previousMember,
          previousAccepted: removedAccepted ? previousAccepted : null,
        );
      }
      rethrow;
    }
    if (!recorded) {
      // 실패한 시도가 표식을 남기지 않게 이전 상태로 되돌린다.
      await _rollbackRestoreOwnerMarker(
        previousMember: previousMember,
        previousAccepted: removedAccepted ? previousAccepted : null,
      );
      return false;
    }
    return true;
  }

  /// 권위 있는 DB 주인이 [memberId] 인지 다시 읽는다. 읽지 못하면 false 로
  /// 두어 되돌리는(안전한) 쪽을 고른다.
  Future<bool> _isCommittedOwner(String memberId) async {
    try {
      return await _readCommittedOwner() == memberId;
    } catch (_) {
      return false;
    }
  }

  /// 복원 확인 경로가 남긴 표식(과 지운 다른 회원의 교환 자격)을 호출 전으로
  /// 되돌리고 디스크에 확정한다.
  Future<void> _rollbackRestoreOwnerMarker({
    required String? previousMember,
    required String? previousAccepted,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    if (previousMember == null) {
      await prefs.remove(prefsMemberIdKey);
    } else {
      await prefs.setString(prefsMemberIdKey, previousMember);
    }
    if (previousAccepted != null) {
      await _storage.write(key: _acceptedKey, value: previousAccepted);
    }
    await PrivateFiles.commitOwnerCredentials(
      appSecureStorageNamespace,
      includeOwnerPreferences: true,
    );
  }

  /// [raw] 자격이 [memberId] 가 아니면 지운다. 손상된 값도 남기지 않는다.
  /// 지웠으면 true.
  Future<bool> _clearForeignAcceptedCredential(
    String? raw,
    String memberId,
  ) async {
    if (raw == null) return false;
    KakaoOwnerCredential? accepted;
    try {
      accepted = KakaoOwnerCredential._decode(raw);
    } on FormatException {
      accepted = null;
    }
    if (accepted != null && accepted.memberId == memberId) return false;
    await _storage.delete(key: _acceptedKey);
    await PrivateFiles.commitOwnerCredentials(appSecureStorageNamespace);
    return true;
  }

  Future<void> prepareOwnerChange(
    String operation,
    KakaoOwnerCandidate candidate,
  ) async {
    final key = '$_preparedKey$operation';
    final encoded = candidate.credential._encode();
    await _storage.write(key: key, value: encoded);
    await PrivateFiles.commitOwnerCredentials(appSecureStorageNamespace);
    if (await _storage.read(key: key) != encoded) {
      throw const FormatException('owner_change_credential');
    }
  }

  Future<void> publishPreparedOwner({
    required String operation,
    required String member,
    required String reference,
  }) async {
    if (await readAcceptedReference() != reference) {
      final raw = await _storage.read(key: '$_preparedKey$operation');
      final credential = KakaoOwnerCredential._decode(raw);
      if (credential?.memberId != member ||
          raw == null ||
          KakaoOwnerCredential._reference(raw) != reference) {
        throw const FormatException('owner_change_credential');
      }
      await _storage.write(key: _acceptedKey, value: raw);
    }
    await PrivateFiles.commitOwnerCredentials(appSecureStorageNamespace);
    if (await readAcceptedReference() != reference) {
      throw const FormatException('owner_change_credential');
    }
  }

  Future<void> discardPreparedOwner(String operation) async {
    await _storage.delete(key: '$_preparedKey$operation');
    await PrivateFiles.commitOwnerCredentials(appSecureStorageNamespace);
  }

  static void invalidateOwnerConfirmations() {
    _attempt++;
    _verifySeq++;
    _slot = null;
  }

  static final _lastLoginIdToken = RestoreTokenHolder();

  /// 서버 복원 진입에서 방금 로그인의 id_token 을 메모리에서 꺼낸다(꺼내면 지운다).
  /// 일반 주인 기록([accept])은 저장된 자격을 쓰므로 이 값을 남기지 않는다.
  String? takeLastLoginIdToken() => _lastLoginIdToken.take();

  static void clearLastLoginIdToken() => _lastLoginIdToken.clear();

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
  final FlutterSecureStorage _storage;

  /// 권위 있는 DB 주인 조회. 시험은 생성자로 끼운다(기본값 `LocalDbService.dbOwner`).
  final Future<String?> Function() _readCommittedOwner;
  static int _attempt = 0;
  static Future<void>? _sdkFlight;
  static bool _accepting = false;

  Future<_OwnerSettings> _settings() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    return (
      generation: prefs.getInt('native_config_generation') ?? 0,
      officialGeneration: StandaloneAuthService.credentialGeneration,
      epoch: prefs.getString(AppPrefsKeys.officialSessionEpoch) ?? '',
      username: prefs.getString(AppPrefsKeys.standaloneUsername),
      member: await currentKakaoId(),
      ownerRevision: prefs.getString(prefsOwnerRevisionKey),
    );
  }

  static String _randomNonce() {
    final random = Random.secure();
    return List.generate(
      32,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  @override
  Future<LocalOwnerResult> verify({
    required LocalOwnerInteraction interaction,
    required bool Function() current,
    Future<Object?> Function()? databaseScope,
    String? serverNonce,
  }) async {
    try {
      while (current()) {
        final candidate = await authenticateCandidate(
          chooseMethod: interaction.chooseMethod,
          current: current,
          databaseScope: databaseScope,
          serverNonce: serverNonce,
        );
        if (candidate == null) break;
        switch (await interaction.confirm(candidate.account)) {
          case LocalOwnerConfirmation.cancel:
            return const LocalOwnerCancelled();
          case LocalOwnerConfirmation.chooseAgain:
            if (!await candidate.isCurrent()) {
              return const LocalOwnerFailure(
                LocalOwnerFailureKind.scopeChanged,
              );
            }
            continue;
          case LocalOwnerConfirmation.accept:
            if (!await candidate.isCurrent()) {
              return const LocalOwnerFailure(
                LocalOwnerFailureKind.scopeChanged,
              );
            }
            return _ConfirmedOwner(this, candidate);
        }
      }
      return const LocalOwnerCancelled();
    } on LocalOwnerFailure catch (error) {
      return error;
    }
  }

  /// Authenticate for one screen without publishing any local owner or session.
  /// A caller can inspect this account before asking for confirmation.
  Future<KakaoOwnerCandidate?> authenticateCandidate({
    required Future<KakaoLoginMethod?> Function(bool talkAvailable)
    chooseMethod,
    required bool Function() current,
    Future<Object?> Function()? databaseScope,
    String? serverNonce,
  }) async {
    if (_nativeAppKey.isEmpty) {
      throw const LocalOwnerFailure(
        LocalOwnerFailureKind.notConfigured,
        'kakao_key_missing',
      );
    }
    const stale = LocalOwnerFailure(LocalOwnerFailureKind.scopeChanged);
    if (_accepting || !current()) throw stale;
    final attempt = ++_attempt;
    bool live() => current() && attempt == _attempt;

    final scope = await _settings();
    final database = await databaseScope?.call();
    Future<bool> scopeCurrent() async =>
        live() &&
        await _settings() == scope &&
        await databaseScope?.call() == database &&
        live();

    try {
      final talkAvailable = await _recordOwnerCheckStep(
        'login',
        () async {
          await _backend.ensureInitialized(_nativeAppKey);
          return _backend.isKakaoTalkInstalled();
        },
      );
      if (!live()) throw stale;
      final method = await _recordOwnerCheckStep(
        'reauth',
        () => chooseMethod(talkAvailable),
      );
      if (!live()) throw stale;
      if (method == null) return null;
      if (method == KakaoLoginMethod.talk && !talkAvailable) {
        throw const LocalOwnerFailure(LocalOwnerFailureKind.unavailable);
      }
      final previous = _sdkFlight;
      if (previous != null) await previous;
      if (!await scopeCurrent()) throw stale;

      final rawNonce = _randomNonce();
      // 서버 복원은 서버가 발급한 1회용 nonce 를 카카오 OIDC nonce 클레임으로
      // 그대로 쓴다(서버 검증용). 일반 주인 확인은 기존처럼 로컬 난수를 해시한다.
      final nonce =
          serverNonce ?? crypto.sha256.convert(utf8.encode(rawNonce)).toString();
      final done = Completer<void>();
      _sdkFlight = done.future;
      final kakao.OAuthToken token;
      final LocalOwnerAccount account;
      try {
        token = await _recordOwnerCheckStep(
          'login',
          () => _backend.login(method, nonce),
        );
        if (!live()) throw stale;
        account = await _recordOwnerCheckStep(
          'local_check_failed',
          () => _backend.account(token, method),
        );
      } finally {
        _sdkFlight = null;
        done.complete();
      }
      if (!RegExp(r'^[1-9][0-9]{0,19}$').hasMatch(account.memberId)) {
        const malformed = LocalOwnerFailure(
          LocalOwnerFailureKind.unknown,
          'kakao_me_failed',
        );
        _reportOwnerCheckStep('local_check_failed', malformed);
        throw malformed;
      }
      if (!await scopeCurrent()) throw stale;
      // F8-5: 복원 전용 메모리 id_token 은 서버 nonce 로그인에서만 채운다.
      // 일반 공유·재확인·계정변경 로그인은 이 슬롯을 건드리지 않는다.
      if (serverNonce != null) _lastLoginIdToken.put(token.idToken);
      return KakaoOwnerCandidate._(
        account,
        // F2: 서버 nonce 로그인 결과는 교환용 자격(id_token·access_token·nonce)을
        // 담지 않는다. nonce 클레임(서버 nonce)과 저장 nonce(로컬 난수)가 달라
        // GoTrue 교환이 실패하고, id_token 이 디스크에 남을 수 있기 때문이다.
        serverNonce == null
            ? KakaoOwnerCredential._(
                account.memberId,
                token.idToken,
                token.accessToken,
                rawNonce,
                _oidcExpiry(token),
              )
            : KakaoOwnerCredential._(
                account.memberId,
                null,
                '',
                '',
                DateTime.fromMillisecondsSinceEpoch(0),
              ),
        scopeCurrent,
        live,
        this,
        usedServerNonce: serverNonce != null,
        restoreIdToken: serverNonce == null ? null : token.idToken,
      );
    } on Exception catch (error) {
      if (!live()) throw stale;
      final failure = _classify(error);
      if (failure != null) throw failure;
      return null;
    }
  }

  // exp is only a local expiry hint. Signature and claims are verified by GoTrue.
  static DateTime _oidcExpiry(kakao.OAuthToken token) {
    final expired = DateTime.fromMillisecondsSinceEpoch(0);
    final parts = token.idToken?.split('.');
    if (parts == null || parts.length != 3) return expired;
    try {
      final claims = jsonDecode(
        utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))),
      );
      final exp = claims is Map ? claims['exp'] : null;
      if (exp is! int || exp < 0 || exp > 8640000000000) return expired;
      final expiry = DateTime.fromMillisecondsSinceEpoch(exp * 1000);
      return expiry.isBefore(token.expiresAt) ? expiry : token.expiresAt;
    } on FormatException {
      return expired;
    }
  }

  /// 실패한 자리를 기존 진단기의 닫힌 단계·코드로 남긴다.
  ///
  /// 단계(phase): 'login' = SDK 로그인 호출(준비·설치 확인·로그인),
  /// 'reauth' = 로그인 방식 선택 콜백, 'local_check_failed' = 주인 조회.
  /// 코드(code)는 실패 종류를 닫힌 어휘로만 적는다. 번호·토큰·키·SDK 오류
  /// 원문은 넘기지 않는다(진단기는 형식 이름까지만 기록한다).
  static void _reportOwnerCheckStep(
    String step,
    LocalOwnerFailure failure, [
    Object? error,
  ]) {
    RuntimeDiagnostics.emit(
      RuntimeDiagEvent.owner,
      RuntimeDiagStage.error,
      phase: step,
      code: switch (failure.kind) {
        LocalOwnerFailureKind.network => 'fetch_failed_retryable',
        LocalOwnerFailureKind.notConfigured => 'local_owner_not_configured',
        LocalOwnerFailureKind.unavailable => 'unavailable',
        // scopeChanged는 LocalOwnerFailure라 이 기록 경로에 닿지 않는다.
        LocalOwnerFailureKind.scopeChanged ||
        LocalOwnerFailureKind.unknown => 'unknown',
      },
      error: error,
    );
  }

  /// [step] 구간의 예외를 닫힌 단계·코드로 기록하고 다시 던진다.
  /// 사용자 취소는 실패가 아니라 기록하지 않는다.
  static Future<T> _recordOwnerCheckStep<T>(
    String step,
    Future<T> Function() body,
  ) async {
    try {
      return await body();
    } on Exception catch (error) {
      final failure = _classify(error);
      if (failure != null) {
        _reportOwnerCheckStep(step, failure, error);
      }
      rethrow;
    }
  }

  static LocalOwnerFailure? _classify(Exception error) => switch (error) {
    PlatformException(code: 'CANCELED') ||
    kakao.KakaoAuthException(error: kakao.AuthErrorCause.accessDenied) ||
    kakao.KakaoClientException(
      reason: kakao.ClientErrorCause.cancelled,
    ) => null,
    SocketException() ||
    TimeoutException() ||
    HttpException() => const LocalOwnerFailure(LocalOwnerFailureKind.network),
    kakao.KakaoAuthException(
      error: kakao.AuthErrorCause.invalidClient ||
          kakao.AuthErrorCause.misconfigured,
    ) =>
      const LocalOwnerFailure(LocalOwnerFailureKind.notConfigured),
    kakao.KakaoClientException(reason: kakao.ClientErrorCause.notSupported) =>
      const LocalOwnerFailure(LocalOwnerFailureKind.unavailable),
    _ => const LocalOwnerFailure(
      LocalOwnerFailureKind.unknown,
      'kakao_check_failed',
    ),
  };

  @override
  Future<bool> accept(
    LocalOwnerVerified result, {
    required Future<bool> Function() current,
    Future<bool> Function()? recordOwner,
  }) async {
    if (_accepting ||
        result is! _ConfirmedOwner ||
        !identical(result.issuer, this)) {
      return false;
    }
    final candidate = result.candidate;
    _accepting = true;
    try {
      if (!await candidate.isCurrent() || !await current()) {
        return false;
      }
      _lastLoginIdToken.clear();
      if (candidate.usedServerNonce) {
        // F2: 서버 nonce 로그인 결과는 교환용 자격이 없다. 보안 저장소에 절대
        // 쓰지 않고(같은 회원의 기존 자격도 덮어쓰지 않는다), 다른 회원의 옛
        // 자격만 지운 뒤 주인 번호 표식만 기록한다. 이후 공유 시작은
        // acceptedCredential == null 이므로 reauthRequired 로 정상 재인증한다.
        if (!await _recordRestoreOwnerMarker(
          memberId: candidate.account.memberId,
          recordOwner: recordOwner,
        )) {
          return false;
        }
        invalidateOwnerConfirmations();
        return true;
      }
      final previous = recordOwner == null
          ? null
          : await _storage.read(key: _acceptedKey);
      if (!await candidate.isCurrent()) return false;
      final encoded = candidate.credential._encode();
      await _storage.write(key: _acceptedKey, value: encoded);
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      final previousMember = prefs.getString(prefsMemberIdKey);
      if (recordOwner != null) {
        await PrivateFiles.commitOwnerCredentials(appSecureStorageNamespace);
        if (await _storage.read(key: _acceptedKey) != encoded) {
          throw const FormatException('owner_credentials_unavailable');
        }
      }
      // R2-1: 복원 경로가 남긴 「확인된 주인 번호」 표식을 일반 accept 도 같은
      // 회원으로 맞춘다. 표식이 옛 회원에 남으면 개인 접근 게이트가 새 주인을
      // 격리(ownerQuarantined)로 막는다. 주인 변경과 같이 디스크에 확정한다.
      await prefs.setString(prefsMemberIdKey, candidate.account.memberId);
      await PrivateFiles.commitOwnerCredentials(
        appSecureStorageNamespace,
        includeOwnerPreferences: true,
      );
      if (recordOwner != null) {
        bool recorded;
        try {
          recorded = await recordOwner();
        } catch (_) {
          // DB 에 이 회원이 이미 커밋된 뒤 응답만 끊긴 경우(acknowledgement loss)
          // 에는 자격과 표식을 남긴다. DB 의 주인 검사가 앱이 다시 뜰 때 권위다.
          // 커밋 전 예외(예: owner_scope_changed)면 호출 전으로 되돌린다.
          if (await _isCommittedOwner(candidate.account.memberId)) {
            invalidateOwnerConfirmations();
          } else {
            await _rollbackAcceptedCredential(
              encoded: encoded,
              previous: previous,
              previousMember: previousMember,
            );
          }
          rethrow;
        }
        if (!recorded) {
          await _rollbackAcceptedCredential(
            encoded: encoded,
            previous: previous,
            previousMember: previousMember,
          );
          return false;
        }
      }
      invalidateOwnerConfirmations();
      return true;
    } finally {
      _accepting = false;
    }
  }

  /// 일반 `accept` 가 쓴 교환 자격과 「확인된 주인 번호」 표식을 호출 전으로
  /// 되돌리고 디스크에 확정한다. 이번 시도가 쓴 값만 되돌려, 확정 응답을 잃은
  /// 다른 경로의 자격을 덮지 않는다.
  Future<void> _rollbackAcceptedCredential({
    required String encoded,
    required String? previous,
    required String? previousMember,
  }) async {
    if (await _storage.read(key: _acceptedKey) == encoded) {
      if (previous == null) {
        await _storage.delete(key: _acceptedKey);
      } else {
        await _storage.write(key: _acceptedKey, value: previous);
      }
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    if (previousMember == null) {
      await prefs.remove(prefsMemberIdKey);
    } else {
      await prefs.setString(prefsMemberIdKey, previousMember);
    }
    await PrivateFiles.commitOwnerCredentials(
      appSecureStorageNamespace,
      includeOwnerPreferences: true,
    );
  }

  Future<KakaoOwnerCredential?> acceptedCredential(String memberId) async {
    final accepted = KakaoOwnerCredential._decode(
      await _storage.read(key: _acceptedKey),
    );
    return accepted?.memberId == memberId ? accepted : null;
  }

  @override
  Future<ImportOwnerTicket?> verifyForImport({
    required ImportPurpose purpose,
    required String sourcePath,
    required LocalOwnerInteraction interaction,
    required bool Function() current,
    Future<Object?> Function()? databaseScope,
  }) async {
    final result = await verify(
      interaction: interaction,
      current: current,
      databaseScope: databaseScope,
    );
    if (result is LocalOwnerCancelled) return null;
    if (result is LocalOwnerFailure) throw result;
    final candidate = result as _ConfirmedOwner;

    final String digest;
    try {
      digest = await _sha256HexOf(File(sourcePath));
    } on Exception {
      throw const LocalOwnerFailure(
        LocalOwnerFailureKind.unknown,
        'import_source_missing',
      );
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final configuration = prefs.getInt('native_config_generation') ?? 0;
    if (!await candidate.candidate.isCurrent()) return null;
    _slot = _DirectTicket(
      nonce: _randomNonce(),
      memberId: candidate.memberId,
      verificationRev: _attempt,
      purpose: purpose,
      sourcePath: sourcePath,
      sourceDigest: digest,
      configRevision: configuration,
      ownerRevision: prefs.getString(prefsOwnerRevisionKey),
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
    await prefs.reload();
    final generation = prefs.getInt('native_config_generation') ?? 0;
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
      reject = ImportTicketFailure.staleTicket;
    } else if (slot.purpose != purpose) {
      reject = ImportTicketFailure.purposeMismatch;
    } else if (slot.memberId != currentMemberId ||
        slot.memberId != fileOwner ||
        slot.memberId != presented.memberId) {
      reject = ImportTicketFailure.memberMismatch;
    } else if (slot.verificationRev != presented.verificationRev) {
      reject = ImportTicketFailure.staleTicket;
    } else if (slot.configRevision != generation ||
        slot.ownerRevision != prefs.getString(prefsOwnerRevisionKey)) {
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
  Future<String?> currentKakaoId() async {
    final accepted = KakaoOwnerCredential._decode(
      await _storage.read(key: _acceptedKey),
    );
    if (accepted != null) return accepted.memberId;
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(prefsMemberIdKey);
  }

  @visibleForTesting
  Future<void> forgetForTest() async {
    _slot = null;
    _attempt++;
    await _storage.delete(key: _acceptedKey);
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(prefsMemberIdKey);
  }
}
