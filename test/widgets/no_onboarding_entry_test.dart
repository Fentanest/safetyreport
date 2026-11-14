// D219: 연동으로 들어가는 길은 지도 탭의 "지도에 자료 공유하기" 버튼 하나뿐이다.
// `CommunityOnboardingScreen(` 생성 호출이 lib에 남아 있으면 실패한다.
// (선언부 1곳 제외 — 호출 0이면 화면 파일 자체가 삭제 대상이다.)
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('no entry point opens the legacy onboarding screen', () {
    final root = Directory('lib');
    var calls = 0;
    var declaration = 0;
    for (final file in root.listSync(recursive: true)) {
      if (file is! File || !file.path.endsWith('.dart')) continue;
      final src = file.readAsStringSync();
      final openers = RegExp(r'CommunityOnboardingScreen\(').allMatches(src);
      calls += openers.length;
      if (file.path.endsWith('community_onboarding_screen.dart')) {
        declaration += openers.length;
      }
    }
    expect(
      calls - declaration,
      0,
      reason: '옛 동의 화면 진입은 지도 탭 버튼 하나로 통일됐다',
    );
  });
}
