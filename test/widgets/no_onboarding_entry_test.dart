// D219 / 이슈 125: 연동으로 들어가는 길은 지도 탭의 "지도에 자료 공유하기" 버튼 하나뿐이다.
// 죽은 옛 온보딩 화면(`CommunityOnboardingScreen`)과 `KakaoLogout` 파일·참조가 lib에 남아 있으면 실패한다.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('legacy onboarding screen and KakaoLogout are completely removed from lib', () {
    expect(
      File('lib/screens/community_onboarding_screen.dart').existsSync(),
      isFalse,
      reason: '옛 동의 화면 파일은 삭제됐다',
    );
    expect(
      File('lib/community/kakao_logout.dart').existsSync(),
      isFalse,
      reason: '옛 KakaoLogout 헬퍼 파일은 삭제됐다',
    );

    final root = Directory('lib');
    final hits = <String>[];
    final pattern = RegExp(r'\b(CommunityOnboardingScreen|KakaoLogout)\b');
    for (final file in root.listSync(recursive: true)) {
      if (file is! File || !file.path.endsWith('.dart')) continue;
      final src = file.readAsStringSync();
      if (pattern.hasMatch(src)) {
        hits.add(file.path);
      }
    }
    expect(
      hits,
      isEmpty,
      reason: 'lib 전체에 CommunityOnboardingScreen/KakaoLogout 참조가 남아 있으면 안 된다',
    );
  });
}
