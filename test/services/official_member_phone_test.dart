import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/official_session.dart';

void main() {
  OfficialSession session(String? phone, {bool native = true}) =>
      OfficialSession(
        token: 'token',
        username: 'member',
        epoch: 'epoch',
        cookies: const {},
        allCookies: native,
        memberPhone: phone,
      );
  test('encrypted native bundle preserves all three phone states', () {
    for (final phone in [null, '', '01012345678', '+821012345678']) {
      expect(
        OfficialSession.decode(
          session(phone).encode(),
          allCookies: true,
        )!.memberPhone,
        phone,
      );
    }
    expect(
      session('01012345678', native: false).encode(),
      isNot(contains('01012345678')),
    );
  });
  test(
    'login accepts only the authenticated member and exact phone syntax',
    () {
      Map<String, dynamic> body(Object? phone, {String id = 'member'}) => {
        'loginList': [
          {'cId': id, 'cPhone2': phone, 'cPhone': '01099999999'},
        ],
      };
      for (final phone in [null, '', '01012345678', '+821012345678']) {
        expect(
          OfficialSession.phoneFromLogin(body(phone), 'member'),
          phone ?? '',
        );
      }
      for (final phone in [
        12345678,
        '010-1234-5678',
        ' 01012345678',
        'masked',
        '+123',
      ]) {
        expect(
          () => OfficialSession.phoneFromLogin(body(phone), 'member'),
          throwsA(isA<OfficialMemberInfoException>()),
        );
      }
      expect(
        () => OfficialSession.phoneFromLogin(body('', id: 'other'), 'member'),
        throwsA(isA<OfficialMemberInfoException>()),
      );
      for (final rows in [
        null,
        [],
        [
          {'cId': 'member'},
          {'cId': 'member'},
        ],
      ]) {
        expect(
          () => OfficialSession.phoneFromLogin({'loginList': rows}, 'member'),
          throwsA(isA<OfficialMemberInfoException>()),
        );
      }
    },
  );
  test(
    'corrupt collected phone is rejected rather than treated as uncollected',
    () {
      final raw = session(
        '01012345678',
      ).encode().replaceFirst('01012345678', 'bad');
      expect(
        () => OfficialSession.decode(raw, allCookies: true),
        throwsA(isA<OfficialMemberInfoException>()),
      );
    },
  );
}
