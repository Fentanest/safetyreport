import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

// Play 계정 삭제 요건: 앱 안에서 계정·자료 삭제 요청 웹 페이지로 가는 경로가 살아 있어야 한다.
// 공유 섹션 위젯은 비공개 상태 클래스라 소스 수준에서 연결을 고정한다.
void main() {
  final source = File('lib/widgets/community_account_card.dart').readAsStringSync();
  test('공유 섹션에 활성 상태의 계정·자료 삭제 요청 버튼이 있고 방침과 같은 주소를 연다', () {
    expect(source, contains("'https://safeauth.worklazy.net/delete-account.html'"));
    expect(RegExp(r"^\s*OutlinedButton\(\s*\n\s*onPressed: widget\.busy \? null : _openDeleteRequest,", multiLine: true).hasMatch(source), isTrue);
    expect(source, contains("child: const Text('계정·자료 삭제 요청')"));
  });
}
