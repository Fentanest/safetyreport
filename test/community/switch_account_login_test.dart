import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/community_auth_service.dart';

import '../support/auth_protocol_adapter.dart';
import 'fake_account.dart';

void main() {
  setUp(installAuthProtocolAdapter);
  tearDown(clearAuthProtocolAdapter);
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<Uri> launched({required bool switchAccount}) async {
    FlutterSecureStorage.setMockInitialValues({});
    Uri? uri;
    final auth = CommunityAuthService(
      config: testAuthConfig(),
      launcher: (u) async {
        uri = u;
        return true;
      },
    );
    await auth.startLogin(switchAccount: switchAccount);
    return uri!;
  }

  test('기본 로그인은 prompt 를 보내지 않는다', () async {
    expect(
      (await launched(switchAccount: false)).queryParameters,
      isNot(contains('prompt')),
    );
  });

  test('다른 카카오 계정으로 로그인은 prompt=login 을 보낸다', () async {
    final q = (await launched(switchAccount: true)).queryParameters;
    expect(q['prompt'], 'login');
    expect(q['provider'], 'kakao');
  });
}
