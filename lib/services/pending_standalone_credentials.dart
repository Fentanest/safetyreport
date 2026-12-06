/// 새 설치에서 Standalone 로그인 화면에 처음 입력한 안전신문고 자격을, 주인 확인·
/// 권한 안내를 지나 설정을 적용할 때까지 **메모리에만** 들고 있는다.
///
/// 디스크·SharedPreferences·보안 저장소에는 절대 쓰지 않는다(실제 저장은 로그인 성공 뒤 기존 경로가 한다).
/// 프로세스가 죽으면 사라지고, 그때는 사용자가 로그인 화면을 한 번 다시 보게 된다(허용).
class PendingStandaloneCredentials {
  String? _username;
  String? _password;
  String? _phone;

  /// 첫 화면에서 공식 로그인까지 마쳤는가. 마쳤으면 두 번째 화면은 다시 로그인하지 않고
  /// 주인 번호가 그대로인지(비대화식)만 확인한 뒤 설정을 적용한다.
  bool _officialLoginDone = false;

  /// 첫 화면에서 직접 확인한 폰 DB 주인(카카오 앱별 회원번호 숫자 문자열).
  String? _ownerMemberId;

  /// 첫 화면에서 빈 DB 복원 후보로 확인했을 때의 서버 nonce·id_token(메모리만).
  String? _restoreNonce;
  String? _restoreIdToken;
  bool _restoreEligible = false;

  bool get officialLoginDone => _officialLoginDone;
  String get ownerMemberId => _ownerMemberId ?? '';
  String? get restoreNonce => _restoreNonce;
  String? get restoreIdToken => _restoreIdToken;
  bool get restoreEligible => _restoreEligible;

  String get username => _username ?? '';
  String get password => _password ?? '';

  /// 사용자가 입력한 그대로의 휴대폰번호(하이픈 포함 가능).
  String get phone => _phone ?? '';

  bool get isEmpty => _username == null;

  void set({
    required String username,
    required String password,
    required String phone,
    bool officialLoginDone = false,
    String? ownerMemberId,
    String? restoreNonce,
    String? restoreIdToken,
    bool restoreEligible = false,
  }) {
    _username = username;
    _password = password;
    _phone = phone;
    _officialLoginDone = officialLoginDone;
    _ownerMemberId = ownerMemberId;
    _restoreNonce = restoreNonce;
    _restoreIdToken = restoreIdToken;
    _restoreEligible = restoreEligible;
  }

  /// 두 번째 화면에서 비밀번호 없이(공식 로그인 생략) 설정을 적용해도 되는가.
  /// 공식 로그인을 마친 때의 아이디·주인 번호와 지금 입력이 같아야 한다.
  /// 다르면 전체(공식 로그인부터)를 다시 한다 — 후보 자격이 기존 설정과 섞이지 않게.
  bool matchesVerified(String username, String? currentOwnerMemberId) {
    if (!_officialLoginDone) return false;
    if (_username != username) return false;
    final owner = _ownerMemberId;
    if (owner == null || owner.isEmpty) return false;
    return owner == currentOwnerMemberId;
  }

  void clear() {
    _username = null;
    _password = null;
    _phone = null;
    _officialLoginDone = false;
    _ownerMemberId = null;
    _restoreNonce = null;
    _restoreIdToken = null;
    _restoreEligible = false;
  }
}
