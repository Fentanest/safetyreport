import 'package:safetyreport/services/community_identity_transition.dart';
import 'dart:convert';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import '../community/fake_account.dart' show testAuthConfig;
import '../support/account_change_storage.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  Map<String, Object?> session({String? kakao}) => {
    'v': 1,
    'access_token': 'synthetic-expired',
    'refresh_token': 'synthetic-refresh',
    'expires_at': 0,
    'user_id': 'synthetic-user',
    'connected_at': '2026-10-01T00:00:00Z',
    'kakao_id': ?kakao,
  };
  for (final oldSession in [true, false]) {
    test(
      'read-only identity performs no HTTP/writes, old session=$oldSession',
      () async {
        FlutterSecureStorage.setMockInitialValues({
          CommunityAuthService.sessionKey: jsonEncode(
            session(kakao: oldSession ? null : '910001'),
          ),
        });
        var requests = 0;
        final storage = AccountChangeStorageProbe();
        final auth = CommunityAuthService(identityTransitions: CommunityIdentityTransition.uncoordinatedForTesting(),
          config: testAuthConfig(),
          storage: storage,
          client: MockClient((_) async {
            requests++;
            throw StateError('HTTP forbidden');
          }),
        );
        final identity = await auth.readAccountChangeIdentity();
        expect(requests, 0);
        expect(storage.events, ['read']);
        if (oldSession) {
          expect(identity, isNull);
        } else {
          expect(identity!.kakaoId, '910001');
          expect(identity.connectedAt, '2026-10-01T00:00:00.000Z');
        }
      },
    );
  }
  test(
    'local identity revision changes before async mode-clear storage work',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      final auth = CommunityAuthService(identityTransitions: CommunityIdentityTransition.uncoordinatedForTesting(), );
      final revision = auth.accountIdentityRevision;
      final pending = auth.clearForModeChange();
      expect(auth.accountIdentityRevision, greaterThan(revision));
      await pending;
    },
  );
}
