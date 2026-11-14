// P2-7/M4: 설정 DB 복원·되돌리기는 fresh 직접 확인 뒤에만 진입한다.
// 변이 M4(복원 경로의 confirmFreshOwnerForImport 호출 제거)를 죽인다.
// 진입점 구조 시험(호출 연결망) — 실제 복원 동작은 OWNER 몫이다.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

String _method(String src, String signature) {
  final start = src.indexOf(signature);
  expect(start, greaterThanOrEqualTo(0), reason: 'missing $signature');
  // 다음 같은 깊이의 메서드까지 자른다(대략 12000자면 충분).
  return src.substring(start, start + 12000);
}

void main() {
  late String src;
  setUpAll(() {
    src = File('lib/screens/settings_screen.dart').readAsStringSync();
  });

  test('M4: restore path verifies fresh owner before importing', () {
    final restore = _method(src, 'Future<void> _restoreDb()');
    final verifyAt = restore.indexOf('confirmFreshOwnerForImport');
    final importAt = restore.indexOf('importFromServerDb');
    final replaceAt = restore.indexOf('replaceFromBackup');
    expect(verifyAt, greaterThanOrEqualTo(0));
    expect(importAt, greaterThan(verifyAt));
    expect(replaceAt, greaterThan(verifyAt));
  });

  test('M4: revert path verifies fresh owner before reverting', () {
    final revert = _method(src, 'Future<void> _revertToPreviousDb()');
    final verifyAt = revert.indexOf('confirmFreshOwnerForImport');
    final revertAt = revert.indexOf('revertToPreviousImport');
    expect(verifyAt, greaterThanOrEqualTo(0));
    expect(revertAt, greaterThan(verifyAt));
  });
}
