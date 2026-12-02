import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/services/local_owner/direct_kakao_owner.dart';
import 'package:safetyreport/services/local_owner/local_owner_identity.dart';
import 'package:safetyreport/community/reconfirmation/official_account_reconfirmation.dart';
import 'package:safetyreport/widgets/local_owner_confirmation.dart';

void main() {
  group('maskKakaoEmail', () {
    final fixture = File(
      'test/fixtures/community-account/binding-check-b4-email.json',
    );
    final samples = (jsonDecode(fixture.readAsStringSync()) as List)
        .cast<Map<String, dynamic>>();
    for (final sample in samples) {
      test('matches server B4 fixture: ${sample['name']}', () {
        final masked = maskKakaoEmail(sample['email'] as String?);
        expect(masked, sample['masked']);
        final binding = CommunityBindingCheck.parse({
          'protocol': 2,
          'state': 'other',
          'binding_revision': '12345678-1234-4234-8234-123456789abc',
          'hint': {'email_masked': sample['masked']},
        }, rechecking: false, protocol: 2);
        expect(binding.maskedEmail, masked);
        expect(binding.maskedNickname, isNull);
      });
    }

    test('brief examples', () {
      expect(maskKakaoEmail('better0101@naver.com'), 'bet***@n***.com');
      expect(maskKakaoEmail('ab@naver.com'), '***@n***.com');
      expect(maskKakaoEmail('abcd@daum.net'), 'ab***@d***.net');
      expect(maskKakaoEmail('a@b.kr'), '***@***.kr');
    });

    test('local-part length boundaries', () {
      expect(maskKakaoEmail('a@x.co'), '***@***.co');
      expect(maskKakaoEmail('ab@x.co'), '***@***.co');
      expect(maskKakaoEmail('abc@x.co'), 'ab***@***.co');
      expect(maskKakaoEmail('abcd@x.co'), 'ab***@***.co');
      expect(maskKakaoEmail('abcde@x.co'), 'abc***@***.co');
    });

    test('domain host boundaries and invalid input', () {
      expect(maskKakaoEmail('abcde@x.co'), 'abc***@***.co');
      expect(maskKakaoEmail('abcde@xy.co'), 'abc***@x***.co');
      expect(maskKakaoEmail(null), isNull);
      expect(maskKakaoEmail(''), isNull);
      expect(maskKakaoEmail('no-at-sign'), isNull);
      expect(maskKakaoEmail('a@b'), isNull);
      expect(maskKakaoEmail(' a@b.co'), isNull);
      expect(maskKakaoEmail('a b@c.co'), isNull);
    });

    test('masked value never exposes the raw address', () {
      const raw = 'better0101@naver.com';
      final masked = maskKakaoEmail(raw)!;
      expect(masked, isNot(raw));
      expect(masked.contains(raw), isFalse);
      expect(masked.contains('better0101'), isFalse);
      expect(masked.contains('naver.com'), isFalse);
    });
  });

  group('maskOfficialUsername', () {
    test('brief examples and boundaries', () {
      expect(maskOfficialUsername('better0101'), 'bet***');
      expect(maskOfficialUsername('abcd'), 'ab***');
      expect(maskOfficialUsername('ab'), '***');
    });

    test('length 1, 3, 5+ and trimming', () {
      expect(maskOfficialUsername('a'), '***');
      expect(maskOfficialUsername(''), '***');
      expect(maskOfficialUsername('abc'), 'ab***');
      expect(maskOfficialUsername('abcde'), 'abc***');
      expect(maskOfficialUsername('  ab  '), '***');
      expect(maskOfficialUsername('  abcde  '), 'abc***');
    });
  });

  testWidgets('confirm dialog renders masked email, never the nickname', (
    tester,
  ) async {
    const account = LocalOwnerAccount(
      memberId: '910001',
      method: KakaoLoginMethod.talk,
      nickname: '홍길동',
      maskedEmail: 'bet***@n***.com',
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => localOwnerInteraction(context).confirm(account),
            child: const Text('열기'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('열기'));
    await tester.pumpAndSettle();
    expect(find.text('이 카카오 계정을 이 휴대폰에 연결할까요?'), findsOneWidget);
    expect(find.textContaining('홍길동'), findsNothing);
    expect(find.text('bet***@n***.com'), findsOneWidget);
    expect(find.text('이 계정 연결하기'), findsOneWidget);
  });

  testWidgets('confirm dialog falls back to member id without email', (
    tester,
  ) async {
    const account = LocalOwnerAccount(
      memberId: '910001',
      method: KakaoLoginMethod.account,
      nickname: '홍길동',
      maskedEmail: null,
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => localOwnerInteraction(context).confirm(account),
            child: const Text('열기'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('열기'));
    await tester.pumpAndSettle();
    expect(find.textContaining('홍길동'), findsNothing);
    expect(find.textContaining('앱 회원번호 910001'), findsOneWidget);
  });
}
