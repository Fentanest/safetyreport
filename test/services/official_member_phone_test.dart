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
        // 번호를 알 수 없음(null) — 로그인 실패가 아니고 다른 값으로 대신하지도 않는다.
        expect(OfficialSession.phoneFromLogin(body(phone), 'member'), isNull);
      }
      expect(
        OfficialSession.phoneFromLogin(body('', id: 'other'), 'member'),
        isNull,
      );
      expect(
        OfficialSession.phoneFromLogin(body('', id: 'Member'), 'member'),
        isNull,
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
          OfficialSession.phoneFromLogin({'loginList': rows}, 'member'),
          isNull,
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
      // Android는 번호 저장 전과 같게 번호만 모르는 세션으로 본다.
      final lenient = OfficialSession.decode(
        raw,
        allCookies: true,
        strictMember: false,
      )!;
      expect(lenient.memberPhone, isNull);
      expect(lenient.memberPhoneChecked, isFalse);
    },
  );
  test('unconfirmed login is remembered without a phone', () {
    final s = OfficialSession(
      token: 't',
      username: 'member',
      epoch: '',
      allCookies: true,
      cookies: const {'JSESSIONID': 'x'},
      memberPhoneChecked: true,
    );
    final back = OfficialSession.decode(s.encode(), allCookies: true)!;
    expect(back.memberPhone, isNull);
    expect(back.memberPhoneChecked, isTrue);
  });
}
